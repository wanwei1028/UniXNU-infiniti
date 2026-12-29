// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "FrameLoop.h"
#ifndef XMETAL_APPLE_REFERENCE
#import "xMetalRender.h"
#import "xMetalIOSurface.h"
#endif
#include <algorithm>
#include <array>
#include <atomic>
#include <cstdio>
#include <cstdint>
#include <time.h>
#include <vector>

@interface xMetalFrameClock : NSObject {
@public
    std::atomic<uint64_t> completion;
}
@end
@implementation xMetalFrameClock
@end

namespace {
#ifdef XMETAL_APPLE_REFERENCE
using Device=id<MTLDevice>;
using Library=id<MTLLibrary>;
using Command=id<MTLCommandBuffer>;
using Queue=id<MTLCommandQueue>;
using Texture=id<MTLTexture>;
#else
using Device=xMetalDevice *;
using Library=xMetalLibrary *;
using Command=xMetalCommandBuffer *;
using Queue=xMetalCommandQueue *;
using Texture=xMetalTexture *;
#endif
constexpr unsigned w=1272, h=2772, warmup=12, frames=warmup+180, depth=3;
constexpr unsigned guard=256, pitch=((w*4+63)&~63)+64, rows=64;
struct Vertex { float position[4], uv[2], tint[4]; };
uint64_t now() { return clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW); }
MTLScissorRect layer(unsigned i)
{
    unsigned x=i*64, y=i*128;
    return {x,y,w-2*x,h-2*y};
}
uint8_t pixel(unsigned x, unsigned y, unsigned c)
{
    return uint8_t((x*89 + y*37 + c*127) ^ (x>>6));
}

struct Row {
    uint64_t begin=0, submit=0, commit=0, wait=0, complete=0, fence=0;
    unsigned status=0, pixels=0;
    bool ok=false;
};
struct Slot {
    Command cmd=nil;
    Texture first=nil, second=nil;
    dispatch_semaphore_t done=dispatch_semaphore_create(0);
    xMetalFrameClock *clock=[xMetalFrameClock new];
    void commit(Row &row)
    {
        auto end=clock;
        auto ready=done;
        [cmd addCompletedHandler:^(Command) {
            end->completion.store(now(),std::memory_order_release);
            dispatch_semaphore_signal(ready);
        }];
        row.submit=now();
        [cmd commit];
        row.commit=now()-row.submit;
    }
    bool retire(Row &row)
    {
        auto start=now();
        auto result=dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC));
        row.wait=now()-start;
        if (result) {
            std::fputs("frame loop timeout\n",stderr);
            return false;
        }
        row.complete=clock->completion.load(std::memory_order_acquire);
        row.status=unsigned(cmd.status);
#ifndef XMETAL_APPLE_REFERENCE
        row.fence=cmd.submittedFence;
        if (!row.fence) return false;
#endif
        if (row.status!=MTLCommandBufferStatusCompleted || cmd.error || row.complete<row.submit) {
            std::fprintf(stderr,"frame loop status %u error %ld\n",row.status,long(cmd.error.code));
            return false;
        }
        cmd=nil;
        return true;
    }
};

using Strip=std::vector<uint8_t>;
void upload(Texture t, Strip &s)
{
    for (unsigned y=0;y<h;y+=rows) {
        const unsigned n=std::min(rows,h-y);
        for (unsigned j=0;j<n;++j)
            for (unsigned x=0;x<w;++x)
                for (unsigned c=0;c<4;++c) s[guard+j*pitch+4*x+c]=pixel(x,y+j,c);
        [t replaceRegion:MTLRegionMake2D(0,y,w,n) mipmapLevel:0 withBytes:s.data()+guard bytesPerRow:pitch];
    }
}
bool check(Texture t, Strip &s, unsigned frame, unsigned target)
{
    for (unsigned y=0;y<h;y+=rows) {
        const unsigned n=std::min(rows,h-y);
        std::fill(s.begin(),s.end(),0x69);
        [t getBytes:s.data()+guard bytesPerRow:pitch fromRegion:MTLRegionMake2D(0,y,w,n) mipmapLevel:0];
        for (unsigned p=0;p<s.size();++p) {
            uint8_t expected=0x69;
            const unsigned off=p-guard;
            if (off<n*pitch && off%pitch<4*w) {
                const unsigned x=off%pitch/4, row=y+off/pitch, c=off%4;
                const unsigned ch=target==1 && !(c&1) ? 2-c : c;
                expected=pixel(x,row,ch);
                if (target!=2) {
                    if (x<w/4 || x>=3*w/4) expected=ch ? 255 : 0;
                    const unsigned top=std::min({3u,x/64,(w-1-x)/64,row/128,(h-1-row)/128});
                    if (top && ch==(top-1+(frame&1))%3) expected=0;
                }
            }
            if (s[p]!=expected) {
                std::fprintf(stderr,"frame %u image %u strip %u byte %u expected %u got %u\n",
                             frame,target,y,p,expected,s[p]);
                return false;
            }
        }
    }
    return true;
}
bool inspect(Device d, Queue q, Texture source, Texture first, Texture second, Strip &s, unsigned frame)
{
    for (unsigned i=0;i<2;++i) @autoreleasepool {
        auto target=i ? second : first;
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:target.pixelFormat width:w height:h mipmapped:NO];
        td.storageMode=MTLStorageModeShared;
        td.usage=MTLTextureUsageRenderTarget;
        auto stage=[d newTextureWithDescriptor:td];
        Slot copy;
        copy.cmd=[q commandBuffer];
        auto enc=[copy.cmd blitCommandEncoder];
        if (!stage || !enc) return false;
        [enc copyFromTexture:target toTexture:stage];
        [enc endEncoding];
        Row row;
        copy.commit(row);
        if (!copy.retire(row) || !check(stage,s,frame,i)) return false;
    }
    return check(source,s,frame,2);
}
}

int runFrameLoop(Device d, Library library, FILE *csv)
{
    if (!csv) return 2;
    std::fputs("frame,phase,encode_ns,commit_ns,wait_ns,begin_ns,submit_ns,complete_ns,fence,status,pixels,result\n",csv);
    auto queue=[d newCommandQueue];
    auto v=[library newFunctionWithName:@"panel32"], f=[library newFunctionWithName:@"border32"];
    if (!queue || !v || !f) return 3;
    auto layout=[MTLVertexDescriptor vertexDescriptor];
    layout.attributes[0].format=layout.attributes[3].format=MTLVertexFormatFloat4;
    layout.attributes[1].format=MTLVertexFormatFloat2;
    layout.attributes[1].offset=offsetof(Vertex,uv);
    layout.attributes[3].offset=offsetof(Vertex,tint);
    layout.layouts[0].stride=sizeof(Vertex);
    auto pipeline=[MTLRenderPipelineDescriptor new];
    pipeline.vertexDescriptor=layout;
    pipeline.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
    pipeline.colorAttachments[1].pixelFormat=MTLPixelFormatBGRA8Unorm;
    NSError *error=nil;
#ifdef XMETAL_APPLE_REFERENCE
    pipeline.vertexFunction=v;
    pipeline.fragmentFunction=f;
    auto state=[d newRenderPipelineStateWithDescriptor:pipeline error:&error];
#else
    auto state=[d newRenderPipelineStateWithDescriptor:pipeline vertexFunction:v fragmentFunction:f error:&error];
#endif
    if (!state || error) {
        std::fprintf(stderr,"frame loop PSO: %s\n",error.description.UTF8String ?: "");
        return 4;
    }
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO];
    td.storageMode=MTLStorageModeShared;
    td.usage=MTLTextureUsageShaderRead;
    auto source=[d newTextureWithDescriptor:td];
    td.storageMode=MTLStorageModePrivate;
    td.allowGPUOptimizedContents=YES;
    td.usage=MTLTextureUsageRenderTarget;
    auto filter=[MTLSamplerDescriptor new];
    filter.minFilter=filter.magFilter=MTLSamplerMinMagFilterNearest;
    auto sampler=[d newSamplerStateWithDescriptor:filter];
    if (!sampler || !source) return 5;
    Strip strip(pitch*rows+2*guard);
    upload(source,strip);
    struct alignas(256) Quad {
        Vertex vertices[4]={
            {{-.5f, .5f,0,1},{0,0},{1,1,1,1}},{{-.5f,-.5f,0,1},{0,2},{1,1,1,1}},
            {{ .5f, .5f,0,1},{2,0},{1,1,1,1}},{{ .5f,-.5f,0,1},{2,2},{1,1,1,1}}};
    } quads[4]{};
    for (unsigned i=1;i<4;++i) for (auto &a:quads[i].vertices) a.tint[i-1]=0;
    struct Uniforms {
        alignas(256) float matrix[16]={2,0,0,0, 0,2,0,0, 0,0,1,0, 0,0,0,1};
        alignas(256) float rect[4]={.5f,.5f,0,0};
        alignas(256) float bounds[8]={.25f,.75f,0,0, 0,1,1,1};
    } params{};
    auto vb=[d newBufferWithBytes:quads length:sizeof(quads) options:MTLResourceStorageModeShared];
    auto constants=[d newBufferWithBytes:&params length:sizeof(params) options:MTLResourceStorageModeShared];
    if (!vb || !constants) return 5;
#ifdef XMETAL_APPLE_REFERENCE
    auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
    for (unsigned i=0;i<2;++i) {
        pass.colorAttachments[i].loadAction=MTLLoadActionDontCare;
        pass.colorAttachments[i].storeAction=MTLStoreActionStore;
    }
#else
    auto pass=[xMetalRenderPassDescriptor new];
    pass.loadAction=pass.secondaryLoadAction=MTLLoadActionDontCare;
    pass.storeAction=pass.secondaryStoreAction=MTLStoreActionStore;
    pass.executionMode=xMetalRenderModeGmemCompressed;
#endif
    std::array<Slot,depth> slots{};
    std::array<Row,frames> data{};
    unsigned done=0;
    auto retire=[&]() {
        auto &row=data[done];
        auto &slot=slots[done%depth];
        if (!slot.retire(row)) return false;
        if (done && (row.complete<=data[done-1].complete
#ifndef XMETAL_APPLE_REFERENCE
                     || row.fence<=data[done-1].fence
#endif
                    )) return false;
        if (!done || done==frames-1) {
            for (auto &other:slots)
                if (&other!=&slot) other.first=other.second=nil;
            if (!inspect(d,queue,source,slot.first,slot.second,strip,done)) return false;
            row.pixels=w*h*2;
        }
        row.ok=true;
        ++done;
        return true;
    };
    bool ok=true;
    for (unsigned i=0;ok && i<frames;++i) @autoreleasepool {
        if (i-done==depth && !retire()) { ok=false; break; }
        auto &slot=slots[i%depth];
        if (i<depth) {
            td.pixelFormat=MTLPixelFormatRGBA8Unorm;
            slot.first=[d newTextureWithDescriptor:td];
            td.pixelFormat=MTLPixelFormatBGRA8Unorm;
            slot.second=[d newTextureWithDescriptor:td];
            if (!slot.first || !slot.second || slot.first.storageMode!=MTLStorageModePrivate ||
                slot.second.storageMode!=MTLStorageModePrivate) return 5;
        }
        auto &row=data[i];
        row.begin=now();
#ifdef XMETAL_APPLE_REFERENCE
        pass.colorAttachments[0].texture=slot.first;
        pass.colorAttachments[1].texture=slot.second;
#else
        pass.colorTexture=slot.first;
        pass.secondaryColorTexture=slot.second;
#endif
        slot.cmd=[queue commandBuffer];
        auto enc=[slot.cmd renderCommandEncoderWithDescriptor:pass];
        if (!enc) { ok=false; break; }
        [enc setRenderPipelineState:state];
        [enc setVertexBuffer:constants offset:offsetof(Uniforms,matrix) atIndex:2];
        [enc setVertexBuffer:constants offset:offsetof(Uniforms,rect) atIndex:3];
        [enc setFragmentBuffer:constants offset:offsetof(Uniforms,bounds) atIndex:1];
        [enc setFragmentTexture:source atIndex:3];
        [enc setFragmentSamplerState:sampler atIndex:0];
        for (unsigned j=0;j<4;++j) {
            const unsigned tint=j ? 1+(j-1+(i&1))%3 : 0;
            [enc setVertexBuffer:vb offset:tint*sizeof(Quad) atIndex:0];
            [enc setScissorRect:layer(j)];
            [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        }
        [enc endEncoding];
        slot.commit(row);
        if (!i) ok=retire();
    }
    while (ok && done<frames) ok=retire();
    for (unsigned i=0;i<frames && data[i].begin;++i) {
        const auto &r=data[i];
        std::fprintf(csv,"%u,%s,%llu,%llu,%llu,%llu,%llu,%llu,%llu,%u,%u,%s\n",
                     i,i<warmup ? "warmup" : "measure",r.submit ? r.submit-r.begin : 0,
                     r.commit,r.wait,r.begin,r.submit,r.complete,r.fence,r.status,r.pixels,r.ok ? "PASS" : "FAIL");
    }
    if (std::fflush(csv) || std::ferror(csv)) return 7;
    return ok ? 0 : 6;
}
