// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetal4.h"
#import "../xMetalResourceID.h"
#include "ComputeCapture.hpp"

namespace {
template<class F> void invalid(F action)
{
    @try { action(); }
    @catch (NSException *e) { CHECK([e.name isEqual:NSInvalidArgumentException]); return; }
    CHECK(false);
}
id<MTLTextureViewPool> pool(xMetalDevice *d,NSUInteger count)
{
    auto desc=[MTLResourceViewPoolDescriptor new];
    desc.resourceViewCount=count;
    desc.label=@"views";
    NSError *error=nil;
    auto p=[(id<MTLDevice>)d newTextureViewPoolWithDescriptor:desc error:&error];
    desc.resourceViewCount=0;
    desc.label=nil;
    if (p) CHECK(!error && p.resourceViewCount==count && p.baseResourceID._impl && p.device==(id)d && [p.label isEqual:@"views"]);
    else CHECK(error);
    return p;
}
void slots(xMetalDevice *d,xMetalDevice *other)
{
    CHECK(!pool(d,0) && !pool(d,NSUIntegerMax));
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:16 height:8 mipmapped:NO];
    td.storageMode=MTLStorageModeShared;
    td.usage=MTLTextureUsageShaderRead;
    auto a=[d newTextureWithDescriptor:td],b=[d newTextureWithDescriptor:td];
    auto dst=pool(d,4),foreign=pool(other,3);
    CHECK(a && b && dst && foreign);
    auto lookup=[&](NSUInteger i) { return xMetalResolveResourceID(d,{dst.baseResourceID._impl+i}); };
    MTLResourceID old{};
    @autoreleasepool {
        auto src=pool(d,4);
        CHECK(src);
        auto v=[MTLTextureViewDescriptor new];
        v.textureType=MTLTextureType2D;
        v.pixelFormat=td.pixelFormat;
        v.levelRange=v.sliceRange=NSMakeRange(0,1);
        v.swizzle=MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed,MTLTextureSwizzleGreen,MTLTextureSwizzleBlue,MTLTextureSwizzleAlpha);
        old=[src setTextureView:(id)a atIndex:0];
        const auto child=[src setTextureView:(id)b descriptor:v atIndex:1];
        v.levelRange=NSMakeRange(2,1);
        CHECK(old._impl==src.baseResourceID._impl && child._impl==old._impl+1);
        CHECK(old._impl!=[(id<MTLTexture>)a gpuResourceID]._impl && !xMetalResolveResourceID(other,old));
        [dst setTextureView:(id)b atIndex:3];
        auto token=[dst copyResourceViewsFromPool:src sourceRange:NSMakeRange(0,3) destinationIndex:1];
        CHECK(token._impl==dst.baseResourceID._impl+1 && !lookup(0) && lookup(1)==a && !lookup(3));
        xMetalTexture *view=lookup(2);
        CHECK(view.parentTexture==b && view.backing==b.backing && view.mipBase==0);
        invalid([&]{ [dst setTextureView:(id)b descriptor:v atIndex:1]; });
        invalid([&]{ [dst setTextureView:(id)b atIndex:4]; });
        auto md=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:16 height:8 mipmapped:NO];
        md.storageMode=MTLStorageModeMemoryless;
        md.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
        auto mem=[d newTextureWithDescriptor:md];
        CHECK(mem);
        auto mv=[MTLTextureViewDescriptor new];
        mv.textureType=MTLTextureType2D;
        mv.pixelFormat=md.pixelFormat;
        mv.levelRange=mv.sliceRange=NSMakeRange(0,1);
        mv.swizzle=MTLTextureSwizzleChannelsMake(MTLTextureSwizzleRed,MTLTextureSwizzleGreen,MTLTextureSwizzleBlue,MTLTextureSwizzleAlpha);
        invalid([&]{ [dst setTextureView:(id)mem atIndex:0]; });
        invalid([&]{ [dst setTextureView:(id)mem descriptor:mv atIndex:0]; });
        invalid([&]{ [dst copyResourceViewsFromPool:foreign sourceRange:NSMakeRange(0,1) destinationIndex:1]; });
        invalid([&]{ [dst copyResourceViewsFromPool:src sourceRange:NSMakeRange(1,NSUIntegerMax) destinationIndex:1]; });
        invalid([&]{ [dst copyResourceViewsFromPool:src sourceRange:NSMakeRange(1,2) destinationIndex:3]; });
        CHECK(lookup(1)==a && lookup(2)==view);
    }
    CHECK(!xMetalResolveResourceID(d,old) && lookup(1)==a && [(xMetalTexture *)lookup(2) parentTexture]==b);
    [dst copyResourceViewsFromPool:dst sourceRange:NSMakeRange(0,3) destinationIndex:1];
    CHECK(!lookup(1) && lookup(2)==a && [(xMetalTexture *)lookup(3) parentTexture]==b);
    [dst copyResourceViewsFromPool:dst sourceRange:NSMakeRange(1,3) destinationIndex:0];
    CHECK(lookup(1)==a && [(xMetalTexture *)lookup(2) parentTexture]==b);
    @autoreleasepool {
        auto transient=[d newTextureWithDescriptor:td];
        [dst setTextureView:(id)transient atIndex:0];
        CHECK(lookup(0)==transient);
    }
    CHECK(!lookup(0));
    dispatch_apply(128,dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^(size_t i) {
        @autoreleasepool {
            auto t=[dst setTextureView:(id)((i&1) ? a : b) atIndex:0];
            id value=xMetalResolveResourceID(d,t);
            CHECK(t._impl==dst.baseResourceID._impl && (value==a || value==b));
        }
    });
}

void dispatchViews(xMetalDevice *d,Capture &wire,NSString *path)
{
    auto data=[NSData dataWithContentsOfFile:path];
    CHECK(data.length);
    std::string reason;
    auto lib=xmetal::air::Library::open(static_cast<const uint8_t *>(data.bytes),data.length,reason);
    CHECK(lib);
    auto code=lib->compileDirectBuffers(d.chipID,"tint",{},reason,xmetal::air::TextureFormat::RGBA8Unorm);
    CHECK(code);
    const auto *binary=reinterpret_cast<const uint8_t *>(code->binary().code);
    wire.binary.assign(binary,binary+code->binary().code_bytes);
    auto library=[d newLibraryWithData:dispatchBytes(data) error:nullptr];
    auto state=[d newComputePipelineStateWithFunction:[library newFunctionWithName:@"tint"] error:nullptr];
    auto src=[d newBufferWithLength:2048 options:0],dst=[d newBufferWithLength:2048 options:0];
    auto desc=[MTLTextureDescriptor textureBufferDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64
                resourceOptions:MTLResourceStorageModeShared usage:MTLTextureUsageShaderRead];
    auto views=pool(d,2);
    CHECK(state && src && dst && views);
    const auto input=[views setTextureViewFromBuffer:(id)src descriptor:desc offset:256 bytesPerRow:256 atIndex:0];
    desc.usage=MTLTextureUsageShaderWrite;
    const auto output=[views setTextureViewFromBuffer:(id)dst descriptor:desc offset:512 bytesPerRow:256 atIndex:1];
    invalid([&]{ [views setTextureViewFromBuffer:(id)dst descriptor:desc offset:2048 bytesPerRow:256 atIndex:1]; });
    wire.starts[0]=src.gpuAddress+256;
    wire.starts[1]=dst.gpuAddress+512;
    wire.words=64;
    auto td=[MTL4ArgumentTableDescriptor new];
    td.maxTextureBindCount=2;
    auto table=[d newArgumentTableWithDescriptor:td error:nullptr];
    [table setTexture:input atIndex:0];
    [table setTexture:output atIndex:1];
    auto queue=[d newMTL4CommandQueue];
    auto alloc=[d newCommandAllocator];
    auto cmd=[d newCommandBuffer];
    auto residency=[(id<MTLDevice>)d newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nullptr];
    CHECK(table && queue && alloc && cmd && residency);
    [residency addAllocation:(id)src];
    [residency addAllocation:(id)dst];
    [residency commit];
    [cmd beginCommandBufferWithAllocator:alloc];
    [cmd useResidencySet:residency];
    auto enc=[cmd computeCommandEncoder];
    [enc setComputePipelineState:(id)state];
    [enc setArgumentTable:table];
    [enc dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
    [enc endEncoding];
    [cmd endCommandBuffer];
    auto done=dispatch_semaphore_create(0);
    auto options=[MTL4CommitOptions new];
    [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback){
        CHECK(!feedback.error);
        dispatch_semaphore_signal(done);
    }];
    __unsafe_unretained id<MTL4CommandBuffer> commands[]={cmd};
    [queue commit:commands count:1 options:options];
    CHECK(!dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)));
    CHECK([views resourceViewCount]==2 && wire.host.events.waits==1);
}
}
int main(int argc,char **argv)
{
    CHECK(argc==2);
    Events events,other;
    @autoreleasepool {
        Capture *wire,*second;
        auto d=open(events,&wire);
        slots(d,open(other,&second));
        dispatchViews(d,*wire,[NSString stringWithUTF8String:argv[1]]);
    }
    CHECK(events.submissions==1 && events.allocations==events.frees && events.maps==events.unmaps);
    std::puts("PASS texture view pool IDs, overlap, weak lifetime, 128 concurrent edits, Metal 4 buffer views at offsets 256 and 512");
}
