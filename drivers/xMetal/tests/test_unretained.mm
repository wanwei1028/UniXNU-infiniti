// SPDX-License-Identifier: BSD-2-Clause-Patent
// Inspect command and BO lifetime only. Never interpret PM4 as drawing or
// evaluate shaders. The host channel never dispatches to a real device.
#import "../xMetalRender.h"
#import "../RecordedWork.hpp"
#include "HostChannel.hpp"
#include "../NativeInline.hpp"
#include <array>

using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
- (Session *)session;
@end

namespace {
void wait(dispatch_semaphore_t semaphore)
{
    CHECK(!dispatch_semaphore_wait(semaphore,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)));
}
struct Gate final : Channel {
    HostChannel host;
    dispatch_semaphore_t entered=dispatch_semaphore_create(0), proceed=dispatch_semaphore_create(0);
    bool timeout=false;
    explicit Gate(Events &events) : host(events) { host.allowBatch=true; }
    IOReturn map(uint32_t token, void **p, uint64_t *bytes) override { return host.map(token,p,bytes); }
    IOReturn unmap(uint32_t token, void *p) override { return host.unmap(token,p); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t method, const void *input, size_t n, void *output, size_t m) override
    {
        if (method!=NativeAdrenoMethodWaitFence) return host.call(method,input,n,output,m);
        NativeAdrenoAbiWaitFence req{};
        CHECK(input && n==sizeof(req) && !output && !m && host.busy);
        std::memcpy(&req,input,n);
        CHECK(req.fence==host.events.submissions && req.timeout_ns && host.batch.buffer_count);
        ++host.events.waits;
        dispatch_semaphore_signal(entered);
        wait(proceed);
        if (timeout) return kIOReturnTimeout;
        host.busy=false;
        return kIOReturnSuccess;
    }
};

xMetalLibrary *library(xMetalDevice *device, const char *path)
{
    auto data=[NSData dataWithContentsOfFile:[NSString stringWithUTF8String:path]];
    CHECK(data.length);
    auto input=dispatch_data_create(data.bytes,data.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    NSError *error=nil;
    auto lib=[device newLibraryWithData:input error:&error];
    CHECK(lib && !error);
    return lib;
}
xMetalTexture *texture(xMetalDevice *device, MTLTextureUsage usage)
{
    auto d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                           width:16 height:16 mipmapped:NO];
    d.usage=usage;
    d.storageMode=MTLStorageModeShared;
    auto t=[device newTextureWithDescriptor:d];
    CHECK(t);
    return t;
}
enum Kind { BufferCopy, Fill, Upload, Download, ImageCopy, BufferKernel, TextureKernel, VertexDraw, FragmentDraw, Mixed };
enum Life { Retained, Borrowed, Descriptor, Held, Expired, Timeout };
NSArray *encode(xMetalCommandBuffer *cmd, xMetalLibrary *matrix, xMetalLibrary *fragments, Kind kind)
{
    auto device=cmd.device;
    auto buffer=[device newBufferWithLength:1024 options:MTLResourceStorageModeShared];
    auto out=[device newBufferWithLength:1024 options:MTLResourceStorageModeShared];
    CHECK(buffer && out);
    if (kind<=ImageCopy || kind==Mixed) {
        auto blit=[cmd blitCommandEncoder];
        if (kind==ImageCopy || kind==Download) {
            auto src=texture(device,MTLTextureUsageShaderRead);
            if (kind==ImageCopy) {
                auto dst=texture(device,MTLTextureUsageShaderWrite);
                [blit copyFromTexture:src toTexture:dst];
                [blit endEncoding];
                return @[src,dst];
            }
            [blit copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
                       sourceSize:MTLSizeMake(16,16,1) toBuffer:buffer destinationOffset:0
           destinationBytesPerRow:64 destinationBytesPerImage:0];
            [blit endEncoding];
            return @[src,buffer];
        }
        if (kind==Upload) {
            auto target=texture(device,MTLTextureUsageShaderRead);
            [blit copyFromBuffer:buffer sourceOffset:0 sourceBytesPerRow:64 sourceBytesPerImage:0
                      sourceSize:MTLSizeMake(16,16,1) toTexture:target destinationSlice:0 destinationLevel:0
               destinationOrigin:MTLOriginMake(0,0,0)];
            [blit endEncoding];
            return @[target,buffer];
        }
        if (kind==Fill) [blit fillBuffer:buffer range:NSMakeRange(0,512) value:17];
        else [blit copyFromBuffer:buffer sourceOffset:0 toBuffer:out destinationOffset:0 size:128];
        [blit endEncoding];
        if (kind==Fill) return @[buffer];
        if (kind==BufferCopy) return @[buffer,out];
    }
    NSError *error=nil;
    if (kind==BufferKernel || kind==TextureKernel || kind==Mixed) {
        auto fn=[matrix newFunctionWithName:kind==BufferKernel ? @"increment" : @"copyPixels"];
        auto state=[device newComputePipelineStateWithFunction:fn error:&error];
        CHECK(state && !error);
        auto ce=[cmd computeCommandEncoder];
        [ce setComputePipelineState:state];
        if (kind==BufferKernel) {
            [ce setBuffer:buffer offset:0 atIndex:0];
            [ce setBuffer:out offset:0 atIndex:1];
            [ce dispatchThreadgroups:MTLSizeMake(2,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
            [ce endEncoding];
            return @[buffer,out,state];
        }
        auto src=texture(device,MTLTextureUsageShaderRead), dst=texture(device,MTLTextureUsageShaderWrite);
        [ce setTexture:src atIndex:0];
        [ce setTexture:dst atIndex:1];
        [ce dispatchThreadgroups:MTLSizeMake(2,2,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
        [ce endEncoding];
        return kind==Mixed ? @[src,dst,buffer,out,state] : @[src,dst,state];
    }
    auto pd=[xMetalRenderPipelineDescriptor new];
    pd.colorPixelFormat=MTLPixelFormatBGRA8Unorm;
    if (kind==VertexDraw) {
        pd.vertexFunction=[matrix newFunctionWithName:@"passVertex"];
        pd.fragmentFunction=[matrix newFunctionWithName:@"passFragment"];
        auto v=[MTLVertexDescriptor vertexDescriptor];
        for (unsigned i=0;i<2;++i) {
            v.attributes[i].format=MTLVertexFormatFloat4;
            v.attributes[i].offset=16*i;
            v.attributes[i].bufferIndex=0;
        }
        v.layouts[0].stride=32;
        pd.vertexDescriptor=v;
    } else {
        pd.vertexFunction=[fragments newFunctionWithName:@"canvas"];
        pd.fragmentFunction=[fragments newFunctionWithName:@"texelAtRebound"];
    }
    auto state=[device newRenderPipelineStateWithDescriptor:pd error:&error];
    CHECK(state && !error);
    auto pass=[xMetalRenderPassDescriptor new];
    auto rt=texture(device,MTLTextureUsageRenderTarget);
    pass.colorTexture=rt;
    pass.loadAction=MTLLoadActionLoad;
    pass.storeAction=MTLStoreActionStore;
    auto re=[cmd renderCommandEncoderWithDescriptor:pass];
    [re setRenderPipelineState:state];
    if (kind==VertexDraw) {
        [re setVertexBuffer:buffer offset:0 atIndex:0];
        [re drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [re endEncoding];
        return @[buffer,rt,state];
    }
    auto src=texture(device,MTLTextureUsageShaderRead);
    std::memset(buffer.contents,0,4);
    [re setFragmentTexture:src atIndex:23];
    [re setFragmentBuffer:buffer offset:0 atIndex:7];
    [re drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [re endEncoding];
    return @[src,buffer,rt,state];
}

void run(xMetalCommandQueue *q, xMetalLibrary *matrix, xMetalLibrary *fragments,
         Kind kind, Life life, Gate &gate, NSUInteger expired=0)
{
    auto &ev=gate.host.events;
    const auto before=ev.submissions;
    xMetalCommandBuffer *cmd=nil;
    if (life==Descriptor) {
        auto d=[MTLCommandBufferDescriptor new];
        d.retainedReferences=NO;
        cmd=[q commandBufferWithDescriptor:d];
        d.retainedReferences=YES;
    } else cmd=life==Retained ? [q commandBuffer] : [q commandBufferWithUnretainedReferences];
    CHECK(cmd && cmd.retainedReferences==(life==Retained));
    __weak id live[5]{};
    NSUInteger count=0;
    __attribute__((objc_precise_lifetime)) NSArray *objects=nil;
    @autoreleasepool {
        objects=encode(cmd,matrix,fragments,kind);
        count=objects.count;
        CHECK(count && count<=5);
        for (NSUInteger i=0;i<count;++i) live[i]=objects[i];
        if (life==Expired) {
            CHECK(expired<count);
            NSMutableArray *kept=[objects mutableCopy];
            [kept removeObjectAtIndex:expired];
            objects=kept;
        } else if (life==Retained) objects=nil;
    }
    if (life==Expired) {
        for (NSUInteger i=0;i<count;++i) CHECK(bool(live[i])==(i!=expired));
        const auto allocated=ev.allocations;
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(cmd.error && cmd.status==MTLCommandBufferStatusError && !cmd.submittedFence &&
              ev.submissions==before && ev.allocations==allocated);
        return;
    }
    __attribute__((objc_precise_lifetime)) xMetalBuffer *idle = nil;
    if (life == Held && kind == Fill) {
        idle = [q.device newBufferWithLength:127 options:MTLResourceStorageModeShared];
        CHECK(idle);
        std::memset(idle.contents, 0x35, 127);
    }
    gate.timeout=life==Timeout;
    [cmd commit];
    wait(gate.entered);
    CHECK(gate.host.busy && ev.submissions==before+1 && ev.waits==ev.submissions);
    CHECK(gate.host.batch.buffer_count==(kind==Mixed?2u:1u));
    const auto allocations=ev.allocations, frees=ev.frees;
    const auto bytes=q.device.currentAllocatedSize;
    if (idle) {
        // The worker is stopped inside WaitFence and still holds its
        // submission lock. The next frame can snapshot unowned bytes or
        // an unrelated, live CPU buffer without waiting for that fence.
        auto *session = q.device.session;
        auto *ptr = static_cast<uint8_t *>(idle.contents);
        auto *ib = gate.host.bo(gate.host.ib.handle).data;
        dispatch_apply(64, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^(size_t i) {
            uint8_t input[64], output[64];
            std::memset(input, int(i), sizeof(input));
            for (unsigned pass = 0; pass < 32; ++pass) {
                CHECK(copyInlineBytes(*session, output, input, sizeof(input)));
                CHECK(!std::memcmp(output, input, sizeof(input)));
                CHECK(copyInlineBytes(*session, output, ptr+63, sizeof(output)));
                for (auto c : output) CHECK(c == 0x35);
                CHECK(!copyInlineBytes(*session, output, ptr+64, sizeof(output)));
                CHECK(!copyInlineBytes(*session, output, ib, sizeof(output)));
                CHECK(!copyInlineBytes(*session, ib, input, sizeof(input)));
                CHECK(!copyInlineBytes(*session, ptr, input, sizeof(input)));
            }
        });
        std::puts("PASS 4096 concurrent snapshots and 8192 range rejections during a blocked host fence");
    }
    @autoreleasepool {
        // Held is normal application use. Borrowed, Descriptor and Timeout
        // intentionally break the caller lifetime rule only on the host.
        if (life!=Held) objects=nil;
        for (NSUInteger i=0;i<count;++i) CHECK(bool(live[i])==(life==Retained || life==Held));
    }
    CHECK(bytes && q.device.currentAllocatedSize==bytes && ev.allocations==allocations && ev.frees==frees);
    dispatch_semaphore_signal(gate.proceed);
    [cmd waitUntilCompleted];
    CHECK(cmd.submittedFence==before+1);
    if (life==Held) {
        for (NSUInteger i=0;i<count;++i) CHECK(live[i] && live[i]==objects[i]);
    }
    if (life==Timeout) {
        CHECK(cmd.error && cmd.status==MTLCommandBufferStatusError && ev.frees==frees);
        uint8_t source = 1, out = 0;
        CHECK(!copyInlineBytes(*q.device.session, &out, &source, 1) && !out);
    } else CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted);
}

// Hold a real operation behind an uncommitted FIFO slot. The liveness test
// has to run on the worker, even after commit and after allocation reuse.
void expireAfterCommit(xMetalCommandQueue *q, xMetalLibrary *matrix,
                       xMetalLibrary *fragments, Gate &gate)
{
    const auto before=gate.host.events.submissions;
    auto first=[q commandBuffer];
    [first enqueue];
    auto next=[q commandBufferWithUnretainedReferences];
    __weak id expired=nil;
    @autoreleasepool {
        __attribute__((objc_precise_lifetime)) NSArray *objects=encode(next,matrix,fragments,Mixed);
        expired=objects.firstObject;
        [next commit];
        CHECK(expired && next.status==MTLCommandBufferStatusCommitted);
    }
    CHECK(!expired && gate.host.events.submissions==before);
    __attribute__((objc_precise_lifetime)) xMetalTexture *replacement=texture(q.device,MTLTextureUsageShaderRead);
    const auto allocated=gate.host.events.allocations;
    [first commit];
    [next waitUntilCompleted];
    CHECK(!first.error && !first.submittedFence && next.error && !next.submittedFence);
    CHECK(replacement && gate.host.events.submissions==before && gate.host.events.allocations==allocated);
}
}

int main(int argc,char **argv)
{
    if (argc!=3) return 2;
    Events ev{};
    @autoreleasepool {
        auto channel=std::make_unique<Gate>(ev);
        auto *gate=channel.get();
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel), session));
        auto device=[[xMetalDevice alloc] initWithSession:session];
        auto q=[device newCommandQueueWithMaxCommandBufferCount:2];
        auto matrix=library(device,argv[1]), fragments=library(device,argv[2]);
        for (auto kind:{BufferCopy,Fill,Upload,Download,ImageCopy,BufferKernel,TextureKernel,VertexDraw,FragmentDraw,Mixed})
        {
            const NSUInteger n=kind==Mixed?5:kind==Fill?1:kind==FragmentDraw?4:kind>=BufferKernel?3:2;
            for (NSUInteger i=0;i<n;++i) @autoreleasepool {
                run(q,matrix,fragments,kind,Expired,*gate,i);
            }
            for (auto life:{Held,Borrowed,Descriptor,Retained}) @autoreleasepool {
                run(q,matrix,fragments,kind,life,*gate);
            }
        }
        expireAfterCommit(q,matrix,fragments,*gate);
        run(q,matrix,fragments,Mixed,Timeout,*gate);
        CHECK(ev.submissions==41 && ev.waits==41);
    }
    std::puts("PASS host BO lifetime, 27 input expirations, one FIFO expiry, 40 retirement checks and one isolated timeout");
}
