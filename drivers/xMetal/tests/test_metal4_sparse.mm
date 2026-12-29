// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <Metal/Metal.h>
#import "../xMetal4.h"
#include "HostChannel.hpp"
#include <algorithm>
#include <array>

using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalDevice (SparseTests)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

namespace {
template<class F> void invalid(F run)
{
    @try { run(); CHECK(false); }
    @catch (NSException *e) { CHECK([e.name isEqual:NSInvalidArgumentException]); }
}

struct Test {
    Events &events;
    id<MTLDevice> device;
    id<MTL4CommandQueue> q;
    Test(Events &trace):events(trace)
    {
        auto channel=std::make_unique<HostChannel>(events);
        channel->allowPrivateBuffers=true;
        channel->device.va_size=32u<<20;
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        device=(id)[[xMetalDevice alloc] initWithSession:std::move(session)];
        q=[device newMTL4CommandQueue];
        CHECK(device && q && !device.supportsPlacementSparse);
    }
    id<MTLHeap> heap(MTLSparsePageSize size,NSUInteger pages)
    {
        auto d=[MTLHeapDescriptor new];
        d.type=MTLHeapTypePlacement;
        d.storageMode=MTLStorageModePrivate;
        d.maxCompatiblePlacementSparsePageSize=size;
        d.size=[device sparseTileSizeInBytesForSparsePageSize:size]*pages;
        auto h=[device newHeapWithDescriptor:d];
        CHECK(h && !h.usedSize);
        return h;
    }
    template<class F> void run(NSArray *resources,F record,BOOL ok=YES,BOOL submits=YES)
    {
        @autoreleasepool {
            auto set=[device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil];
            for (id obj in resources) [set addAllocation:obj];
            [set commit];
            auto allocator=[device newCommandAllocator];
            auto cmd=[device newCommandBuffer];
            [cmd beginCommandBufferWithAllocator:allocator];
            [cmd useResidencySet:set];
            auto e=[cmd computeCommandEncoder];
            [e barrierAfterQueueStages:MTLStageResourceState beforeStages:MTLStageBlit
                     visibilityOptions:MTL4VisibilityOptionDevice];
            record(e);
            [e endEncoding];
            [cmd endCommandBuffer];
            auto before=events.submissions;
            auto done=dispatch_semaphore_create(0);
            auto options=[MTL4CommitOptions new];
            __block NSError *error=nil;
            [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
                error=feedback.error;
                dispatch_semaphore_signal(done);
            }];
            __unsafe_unretained id<MTL4CommandBuffer> commands[]={cmd};
            [q commit:commands count:1 options:options];
            CHECK(!dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)));
            if (bool(error)==ok) NSLog(@"unexpected feedback %@",error);
            CHECK(!error==ok && events.submissions==before+(ok && submits));
            [allocator reset];
        }
    }
    void copy(NSArray *resources,id<MTLBuffer> src,id<MTLBuffer> dst,NSUInteger bytes,
              BOOL ok=YES,BOOL submits=YES)
    {
        run(resources,[&](auto e) { [e copyFromBuffer:src sourceOffset:0 toBuffer:dst destinationOffset:0 size:bytes]; },
            ok,submits);
    }
};

void buffers(Test &t,MTLSparsePageSize size)
{
    auto d=t.device;
    const NSUInteger page=[d sparseTileSizeInBytesForSparsePageSize:size],n=3*page;
    auto h=t.heap(size,3);
    auto a=[d newBufferWithLength:n options:MTLResourceStorageModePrivate placementSparsePageSize:size];
    auto b=[d newBufferWithLength:n options:MTLResourceStorageModePrivate placementSparsePageSize:size];
    auto src=[d newBufferWithLength:n options:0],dst=[d newBufferWithLength:n options:0];
    CHECK(a && b && !a.contents && !a.gpuAddress && !a.allocatedSize && a.sparseBufferTier==MTLBufferSparseTier1);
    CHECK(src && dst);
    auto input=static_cast<uint8_t *>(src.contents),out=static_cast<uint8_t *>(dst.contents);
    for (NSUInteger i=0;i<n;++i) input[i]=uint8_t((i%251)+1);
    auto resources=@[h,a,b,src,dst];
    auto gate=[d newSharedEvent],ready=[d newSharedEvent];
    [t.q waitForEvent:gate value:1];
    MTL4UpdateSparseBufferMappingOperation initial[]={
        {MTLSparseTextureMappingModeMap,{0,1},1},{MTLSparseTextureMappingModeMap,{2,1},0}};
    [t.q updateBufferMappings:a heap:h operations:initial count:2];
    initial[0].bufferRange.location=1;
    MTL4CopySparseBufferMappingOperation aliases[]={{NSMakeRange(0,1),2},{NSMakeRange(2,1),0}};
    [t.q copyBufferMappingsFromBuffer:a toBuffer:b operations:aliases count:2];
    aliases[0].destinationOffset=1;
    [t.q signalEvent:ready value:2];
    CHECK(![ready waitUntilSignaledValue:2 timeoutMS:10]);
    auto independent=[d newMTL4CommandQueue];
    std::swap(independent,t.q);
    // Neither the update nor its mapping copy may publish a page before
    // the wait. Writes through a different queue must still disappear.
    t.copy(resources,src,a,n,YES,NO);
    t.copy(resources,src,b,n,YES,NO);
    std::swap(independent,t.q);
    gate.signaledValue=1;
    CHECK([ready waitUntilSignaledValue:2 timeoutMS:1000]);
    CHECK(h.usedSize==2*page);
    t.copy(resources,src,a,n);
    memset(out,0xcd,n);
    t.copy(resources,b,dst,n);
    CHECK(!memcmp(out,input+2*page,page) && !memcmp(out+2*page,input,page));
    for (NSUInteger i=page;i<2*page;++i) CHECK(!out[i]);
    // Blit writes through an alias and an ordinary exact placement buffer
    // must both reach the original tile. Writes into the hole disappear.
    t.run(resources,[&](auto e) { [e fillBuffer:b range:NSMakeRange(page-8,page+16) value:0x9b]; });
    auto exact=[h newBufferWithLength:page options:MTLResourceStorageModePrivate offset:0];
    CHECK(exact && exact.heapOffset==0 && h.usedSize==2*page);
    t.copy(resources,a,dst,n);
    for (NSUInteger i=0;i<n;++i) {
        bool changed=i<8 || i>=n-8;
        CHECK(out[i]==(changed ? 0x9b : i>=page && i<2*page ? 0 : input[i]));
    }
    t.copy(resources,exact,dst,page);
    CHECK(!memcmp(out,input+2*page,page-8) && out[page-1]==0x9b);
    t.copy(resources,src,exact,page);
    t.copy(resources,b,dst,page);
    CHECK(!memcmp(out,input,page));
    MTL4UpdateSparseBufferMappingOperation unmap{MTLSparseTextureMappingModeUnmap,{0,3},NSUIntegerMax};
    [t.q updateBufferMappings:a heap:nil operations:&unmap count:1];
    t.copy(resources,src,a,n,YES,NO);
    t.copy(resources,a,dst,n);
    CHECK(std::all_of(out,out+n,[](uint8_t x){return !x;}));
    t.copy(resources,b,dst,page);
    CHECK(!memcmp(out,input,page));
    [t.q updateBufferMappings:b heap:nil operations:&unmap count:1];
    MTL4UpdateSparseBufferMappingOperation remap{MTLSparseTextureMappingModeMap,{0,2},0};
    [t.q updateBufferMappings:a heap:h operations:&remap count:1];
    t.copy(resources,a,dst,n);
    CHECK(!memcmp(out,input,page) && out[page]==0x9b && out[2*page]==0);
    t.copy(@[a,dst],a,dst,n,NO);
    t.copy(@[h,dst],a,dst,n,NO);
    t.copy(resources,a,dst,n-1,NO);
    t.copy(resources,a,dst,n+4,NO);
    t.copy(resources,a,exact,page,NO);
    MTL4CopySparseBufferMappingOperation swap[]={{NSMakeRange(0,1),1},{NSMakeRange(1,1),0}};
    [t.q copyBufferMappingsFromBuffer:a toBuffer:a operations:swap count:2];
    t.copy(resources,a,dst,n);
    CHECK(out[0]==0x9b && !memcmp(out+page,input,page));
    // A copied hole replaces the previous mapping. It doesn't zero the
    // physical page, still accessible through an ordinary heap placement.
    [t.q copyBufferMappingsFromBuffer:b toBuffer:a operations:swap count:2];
    t.copy(resources,src,a,n,YES,NO);
    t.copy(resources,exact,dst,page);
    CHECK(!memcmp(out,input,page));
    std::printf("PASS sparse buffers %lu KiB, queue wait, snapshot, swapped aliases, holes, exact placement and remap\n",page/1024);
}

void invalidMappings(Test &t)
{
    auto d=t.device;
    const auto size=MTLSparsePageSize16;
    const auto page=[d sparseTileSizeInBytesForSparsePageSize:size];
    auto h=t.heap(size,6);
    auto a=[d newBufferWithLength:3*page options:MTLResourceStorageModePrivate placementSparsePageSize:size];
    auto b=[d newBufferWithLength:4*page options:MTLResourceStorageModePrivate placementSparsePageSize:MTLSparsePageSize64];
    auto src=[d newBufferWithLength:3*page options:0];
    CHECK(a && b && src && ![d newBufferWithLength:page options:0 placementSparsePageSize:size]);
    CHECK(![d newBufferWithLength:0 options:MTLResourceStorageModePrivate placementSparsePageSize:size]);
    MTL4UpdateSparseBufferMappingOperation update[]={
        {MTLSparseTextureMappingModeMap,{0,1},0},{MTLSparseTextureMappingModeMap,{1,1},NSUIntegerMax}};
    invalid([&] { [t.q updateBufferMappings:a heap:h operations:update count:2]; });
    invalid([&] { [t.q updateBufferMappings:a heap:nil operations:update count:1]; });
    invalid([&] { [t.q updateBufferMappings:b heap:h operations:update count:1]; });
    invalid([&] { [t.q updateBufferMappings:src heap:h operations:update count:1]; });
    invalid([&] { [t.q updateBufferMappings:a heap:h operations:update count:0]; });
    update[1].heapOffset=2;
    update[1].bufferRange=NSMakeRange(0,2);
    invalid([&] { [t.q updateBufferMappings:a heap:h operations:update count:2]; });
    update[1].bufferRange=NSMakeRange(2,NSUIntegerMax);
    invalid([&] { [t.q updateBufferMappings:a heap:h operations:update count:2]; });
    update[1].bufferRange=NSMakeRange(1,1);
    update[1].mode=MTLSparseTextureMappingMode(3);
    invalid([&] { [t.q updateBufferMappings:a heap:h operations:update count:2]; });
    MTL4CopySparseBufferMappingOperation alias{NSMakeRange(0,1),0};
    invalid([&] { [t.q copyBufferMappingsFromBuffer:a toBuffer:b operations:&alias count:1]; });
    alias.destinationOffset=NSUIntegerMax;
    invalid([&] { [t.q copyBufferMappingsFromBuffer:a toBuffer:a operations:&alias count:1]; });
    CHECK(!h.usedSize);
    auto overlap=[h newBufferWithLength:2*page options:MTLResourceStorageModePrivate offset:2*page];
    CHECK(overlap && h.usedSize==2*page);
    update[1].mode=MTLSparseTextureMappingModeMap;
    invalid([&] { [t.q updateBufferMappings:a heap:h operations:update count:2]; });
    CHECK(h.usedSize==2*page);
    t.copy(@[h,a,src],src,a,3*page,YES,NO);
    CHECK(overlap.heapOffset==2*page);
    std::puts("PASS sparse buffer validation, overflow, alias conflict, allocation rollback and no partial publication");
}

void lifetime(Test &t)
{
    auto d=t.device;
    auto size=MTLSparsePageSize16;
    auto page=[d sparseTileSizeInBytesForSparsePageSize:size];
    auto alias=[d newBufferWithLength:page options:MTLResourceStorageModePrivate placementSparsePageSize:size];
    auto src=[d newBufferWithLength:page options:0],dst=[d newBufferWithLength:page options:0];
    memset(src.contents,0x67,page);
    __weak id<MTLHeap> weak;
    @autoreleasepool {
        auto h=t.heap(size,1);
        weak=h;
        auto original=[d newBufferWithLength:page options:MTLResourceStorageModePrivate placementSparsePageSize:size];
        MTL4UpdateSparseBufferMappingOperation map{MTLSparseTextureMappingModeMap,{0,1},0};
        [t.q updateBufferMappings:original heap:h operations:&map count:1];
        t.copy(@[h,original,src],src,original,page);
        MTL4CopySparseBufferMappingOperation copy{NSMakeRange(0,1),0};
        [t.q copyBufferMappingsFromBuffer:original toBuffer:alias operations:&copy count:1];
        map.mode=MTLSparseTextureMappingModeUnmap;
        [t.q updateBufferMappings:original heap:nil operations:&map count:1];
    }
    auto ready=[d newSharedEvent];
    [t.q signalEvent:ready value:1];
    CHECK([ready waitUntilSignaledValue:1 timeoutMS:1000]);
    @autoreleasepool {
        auto h=weak;
        CHECK(h && h.usedSize==page);
        t.copy(@[h,alias,dst],alias,dst,page);
        CHECK(!memcmp(src.contents,dst.contents,page));
    }
    MTL4UpdateSparseBufferMappingOperation unmap{MTLSparseTextureMappingModeUnmap,{0,1},0};
    [t.q updateBufferMappings:alias heap:nil operations:&unmap count:1];
    [t.q signalEvent:ready value:2];
    CHECK([ready waitUntilSignaledValue:2 timeoutMS:1000]);
    CHECK(!weak);
    std::puts("PASS alias retains its heap after source destruction and releases the last reference on unmap");
}

void textures(Test &t)
{
    auto d=t.device;
    auto size=MTLSparsePageSize16;
    auto tile=[d sparseTileSizeWithTextureType:MTLTextureType2D pixelFormat:MTLPixelFormatRGBA8Unorm
                                  sampleCount:1 sparsePageSize:size];
    CHECK(tile.width*tile.height*4==16384);
    auto w=2*tile.width-3,h=2*tile.height-1,pitch=4*(w+7),n=pitch*h;
    auto heap=t.heap(size,4);
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO];
    td.storageMode=MTLStorageModePrivate;
    td.placementSparsePageSize=size;
    td.usage=MTLTextureUsageUnknown;
    auto a=[d newTextureWithDescriptor:td],b=[d newTextureWithDescriptor:td];
    auto src=[d newBufferWithLength:n options:0],dst=[d newBufferWithLength:n options:0];
    CHECK(a && b && a.isSparse && !a.allocatedSize && a.width==w && a.height==h && src && dst);
    auto input=static_cast<uint32_t *>(src.contents),out=static_cast<uint32_t *>(dst.contents);
    for (NSUInteger i=0;i<n/4;++i) input[i]=uint32_t(0x81000000+i);
    auto resources=@[heap,a,b,src,dst];
    MTL4UpdateSparseTextureMappingOperation update{MTLSparseTextureMappingModeMap,MTLRegionMake2D(0,0,2,2),0,0,0};
    auto bad=update;
    bad.textureLevel=1;
    invalid([&] { [t.q updateTextureMappings:a heap:heap operations:&bad count:1]; });
    bad=update;
    bad.textureSlice=1;
    invalid([&] { [t.q updateTextureMappings:a heap:heap operations:&bad count:1]; });
    bad=update;
    bad.textureRegion.size.height=NSUIntegerMax;
    invalid([&] { [t.q updateTextureMappings:a heap:heap operations:&bad count:1]; });
    bad=update;
    bad.heapOffset=1;
    invalid([&] { [t.q updateTextureMappings:a heap:heap operations:&bad count:1]; });
    invalid([&] { [t.q updateTextureMappings:a heap:nil operations:&update count:1]; });
    CHECK(!heap.usedSize);
    [t.q updateTextureMappings:a heap:heap operations:&update count:1];
    MTL4CopySparseTextureMappingOperation alias{MTLRegionMake2D(0,0,1,2),0,0,MTLOriginMake(1,0,0),0,0};
    auto invalidAlias=alias;
    invalidAlias.destinationOrigin.x=2;
    invalid([&] { [t.q copyTextureMappingsFromTexture:a toTexture:b operations:&invalidAlias count:1]; });
    invalidAlias=alias;
    invalidAlias.sourceSlice=1;
    invalid([&] { [t.q copyTextureMappingsFromTexture:a toTexture:b operations:&invalidAlias count:1]; });
    invalidAlias=alias;
    invalidAlias.destinationLevel=1;
    invalid([&] { [t.q copyTextureMappingsFromTexture:a toTexture:b operations:&invalidAlias count:1]; });
    [t.q copyTextureMappingsFromTexture:a toTexture:b operations:&alias count:1];
    auto upload=[&](id<MTLTexture> texture) {
        t.run(resources,[&](auto e) {
            [e copyFromBuffer:src sourceOffset:0 sourceBytesPerRow:pitch sourceBytesPerImage:n sourceSize:MTLSizeMake(w,h,1)
                    toTexture:texture destinationSlice:0 destinationLevel:0 destinationOrigin:MTLOriginMake(0,0,0)];
        });
    };
    auto read=[&](id<MTLTexture> texture) {
        memset(out,0xcd,n);
        t.run(resources,[&](auto e) {
            [e copyFromTexture:texture sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0) sourceSize:MTLSizeMake(w,h,1)
                       toBuffer:dst destinationOffset:0 destinationBytesPerRow:pitch destinationBytesPerImage:n];
        });
        for (NSUInteger y=0;y<h;++y) for (NSUInteger x=w;x<pitch/4;++x) CHECK(out[y*pitch/4+x]==0xcdcdcdcdu);
    };
    upload(a);
    read(b);
    for (NSUInteger y=0;y<h;++y) for (NSUInteger x=0;x<w;++x)
        CHECK(out[y*pitch/4+x]==(x<tile.width ? 0 : input[y*pitch/4+x-tile.width]));
    upload(b);
    read(a);
    for (NSUInteger y=0;y<h;++y) for (NSUInteger x=0;x<w;++x)
        CHECK(out[y*pitch/4+x]==input[y*pitch/4+x+(x<w-tile.width ? tile.width : 0)]);
    update.mode=MTLSparseTextureMappingModeUnmap;
    update.textureRegion=MTLRegionMake2D(0,0,2,1);
    update.heapOffset=NSUIntegerMax;
    [t.q updateTextureMappings:a heap:nil operations:&update count:1];
    read(a);
    for (NSUInteger y=0;y<tile.height;++y) for (NSUInteger x=0;x<w;++x) CHECK(!out[y*pitch/4+x]);
    read(b);
    CHECK(out[tile.width]==input[tile.width]);
    std::puts("PASS sparse 2D RGBA8 placement, two-row tile aliases, partial edge blocks, row guards and independent unmap");
}

void volumes(Test &t)
{
    auto d=t.device;
    auto hd=MTLSparsePageSize16;
    const NSUInteger w=32,h=32,z=3,pitch=w*4+16,stride=pitch*h+64,n=stride*z;
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:w height:h mipmapped:NO];
    td.textureType=MTLTextureType3D;
    td.depth=z;
    td.storageMode=MTLStorageModePrivate;
    td.placementSparsePageSize=hd;
    td.usage=MTLTextureUsageShaderRead;
    auto a=[d newTextureWithDescriptor:td],b=[d newTextureWithDescriptor:td];
    auto src=[d newBufferWithLength:n options:0],dst=[d newBufferWithLength:n options:0];
    auto heap=t.heap(hd,6);
    CHECK(a && b && a.isSparse && a.depth==z && a.arrayLength==1 && src && dst);
    td.arrayLength=2;
    CHECK(![d newTextureWithDescriptor:td]);
    td.arrayLength=1;
    td.mipmapLevelCount=2;
    CHECK([d newTextureWithDescriptor:td]);
    td.mipmapLevelCount=7;
    CHECK(![d newTextureWithDescriptor:td]);
    td.mipmapLevelCount=1;
    td.width=td.height=128;
    CHECK(![d newTextureWithDescriptor:td]); // 16 pages per z plane
    auto resources=@[heap,a,b,src,dst];
    MTL4UpdateSparseTextureMappingOperation op{MTLSparseTextureMappingModeMap,MTLRegionMake3D(0,0,0,1,1,z),0,0,0};
    for (unsigned k=0;k<4;++k) {
        auto bad=op;
        if (k==0) bad.textureSlice=1;
        if (k==1) bad.textureRegion.origin.z=1;
        if (k==2) bad.textureRegion.size.depth=NSUIntegerMax;
        if (k==3) bad.heapOffset=4;
        invalid([&] { [t.q updateTextureMappings:a heap:heap operations:&bad count:1]; });
    }
    CHECK(!heap.usedSize);
    [t.q updateTextureMappings:a heap:heap operations:&op count:1];
    op.heapOffset=z;
    [t.q updateTextureMappings:b heap:heap operations:&op count:1];
    auto input=static_cast<uint8_t *>(src.contents),out=static_cast<uint8_t *>(dst.contents);
    for (NSUInteger i=0;i<n;++i) input[i]=uint8_t(i%251+1);
    auto upload=[&](NSUInteger bytes,BOOL ok) {
        t.run(resources,[&](auto e) {
            [e copyFromBuffer:src sourceOffset:0 sourceBytesPerRow:pitch sourceBytesPerImage:bytes
                   sourceSize:MTLSizeMake(w,h,z) toTexture:a destinationSlice:0 destinationLevel:0
            destinationOrigin:MTLOriginMake(0,0,0)];
        },ok);
    };
    upload(0,NO);
    upload(NSUIntegerMax,NO);
    upload(stride,YES);
    t.run(resources,[&](auto e) { [e copyFromTexture:a toTexture:b]; });
    auto verify=[&](bool remapped) {
        memset(out,0xa7,n);
        t.run(resources,[&](auto e) {
            [e copyFromTexture:b sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
                    sourceSize:MTLSizeMake(w,h,z) toBuffer:dst destinationOffset:0
        destinationBytesPerRow:pitch destinationBytesPerImage:stride];
        });
        for (NSUInteger plane=0;plane<z;++plane) for (NSUInteger i=0;i<stride;++i) {
            const bool guard=i>=pitch*h || i%pitch>=w*4;
            auto from=remapped && plane!=0 ? plane-1 : plane;
            auto expected=guard ? 0xa7 : remapped && !plane ? 0 : input[from*stride+i];
            CHECK(out[plane*stride+i]==expected);
        }
    };
    verify(false);
    MTL4CopySparseTextureMappingOperation alias{MTLRegionMake3D(0,0,0,1,1,2),0,0,MTLOriginMake(0,0,1),0,0};
    auto bad=alias;
    bad.destinationOrigin.z=2;
    invalid([&] { [t.q copyTextureMappingsFromTexture:a toTexture:b operations:&bad count:1]; });
    [t.q copyTextureMappingsFromTexture:a toTexture:b operations:&alias count:1];
    op.mode=MTLSparseTextureMappingModeUnmap;
    [t.q updateTextureMappings:a heap:nil operations:&op count:1];
    op.textureRegion.size.depth=1;
    [t.q updateTextureMappings:b heap:nil operations:&op count:1];
    verify(true);
    std::puts("PASS sparse 3D depth, plane stride, offsets, holes, independent aliases and bounds");
}

void volumeMips(Test &t)
{
    auto d=t.device;
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
        width:17 height:9 mipmapped:NO];
    td.textureType=MTLTextureType3D;
    td.depth=11;
    td.mipmapLevelCount=5;
    td.storageMode=MTLStorageModePrivate;
    td.placementSparsePageSize=MTLSparsePageSize16;
    td.usage=MTLTextureUsageShaderRead;
    auto a=[d newTextureWithDescriptor:td],b=[d newTextureWithDescriptor:td];
    CHECK(a && b && a.depth==11 && a.firstMipmapInTail==5 && !a.tailSizeInBytes);
    td.width=td.height=1;
    td.depth=16;
    CHECK([d newTextureWithDescriptor:td]); // depth determines chain length
    td.depth=15;
    CHECK(![d newTextureWithDescriptor:td]);
    td.width=td.height=512;
    td.depth=2;
    td.mipmapLevelCount=2;
    CHECK(![d newTextureWithDescriptor:td]); // last z stride cannot fit four bits
    td.width=2049;
    CHECK(![d newTextureWithDescriptor:td]);

    // At level 1 the logical extent is 8x4x5. Map only z planes [1,4).
    constexpr NSUInteger pitch=48,stride=232,n=3*stride;
    auto src=[d newBufferWithLength:n options:0],dst=[d newBufferWithLength:n options:0];
    auto heap=t.heap(MTLSparsePageSize16,6);
    auto resources=@[heap,a,b,src,dst];
    MTL4UpdateSparseTextureMappingOperation op{MTLSparseTextureMappingModeMap,MTLRegionMake3D(0,0,1,1,1,3),1,0,0};
    for (unsigned k=0;k<4;++k) {
        auto bad=op;
        if (k==0) bad.textureSlice=1;
        if (k==1) bad.textureRegion.origin.z=3;
        if (k==2) bad.textureLevel=2;
        if (k==3) bad.textureRegion.origin.z=NSUIntegerMax;
        invalid([&] { [t.q updateTextureMappings:a heap:heap operations:&bad count:1]; });
    }
    MTL4CopySparseTextureMappingOperation copy{op.textureRegion,1,0,MTLOriginMake(0,0,2),1,0};
    auto bad=copy;
    bad.destinationLevel=2;
    invalid([&] { [t.q copyTextureMappingsFromTexture:a toTexture:b operations:&bad count:1]; });
    bad=copy;
    bad.sourceLevel=2;
    invalid([&] { [t.q copyTextureMappingsFromTexture:a toTexture:b operations:&bad count:1]; });
    CHECK(!heap.usedSize);
    [t.q updateTextureMappings:a heap:heap operations:&op count:1];
    op.heapOffset=3;
    [t.q updateTextureMappings:b heap:heap operations:&op count:1];
    auto input=static_cast<uint8_t *>(src.contents),output=static_cast<uint8_t *>(dst.contents);
    for (unsigned i=0;i<n;++i) input[i]=uint8_t(1+i%251);
    auto upload=[&](NSUInteger level,NSUInteger z,NSUInteger count,BOOL ok) {
        t.run(resources,[&](auto e) {
            [e copyFromBuffer:src sourceOffset:0 sourceBytesPerRow:pitch sourceBytesPerImage:stride
                   sourceSize:MTLSizeMake(8,4,count) toTexture:a destinationSlice:0 destinationLevel:level
            destinationOrigin:MTLOriginMake(0,0,z)];
        },ok);
    };
    upload(1,3,3,NO);
    upload(1,5,1,NO);
    upload(NSUIntegerMax,0,2,NO);
    upload(1,1,3,YES);
    t.run(resources,[&](auto e) { [e copyFromTexture:a toTexture:b]; });
    for (bool alias:{false,true}) {
        if (alias) {
            [t.q copyTextureMappingsFromTexture:a toTexture:b operations:&copy count:1];
            op.mode=MTLSparseTextureMappingModeUnmap;
            [t.q updateTextureMappings:a heap:nil operations:&op count:1];
        }
        memset(output,0xa7,n);
        t.run(resources,[&](auto e) {
            [e copyFromTexture:b sourceSlice:0 sourceLevel:1 sourceOrigin:MTLOriginMake(0,0,alias ? 2 : 1)
                    sourceSize:MTLSizeMake(8,4,3) toBuffer:dst destinationOffset:0
        destinationBytesPerRow:pitch destinationBytesPerImage:stride];
        });
        for (unsigned i=0;i<n;++i) {
            const auto row=i%stride;
            CHECK(output[i]==(row>=pitch*4 || row%pitch>=32 ? 0xa7 : input[i]));
        }
    }
    std::puts("PASS sparse 3D mip copies, shrinking depth, shifted mapping aliases, pitch and plane guards, 12 rejections");
}

void invalidShapes(Test &t)
{
    auto d=t.device;
    auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
        width:64 height:64 mipmapped:NO];
    desc.storageMode=MTLStorageModePrivate;
    desc.placementSparsePageSize=MTLSparsePageSize16;
    desc.usage=MTLTextureUsageShaderRead;
    desc.mipmapLevelCount=7;
    auto mip=[d newTextureWithDescriptor:desc];
    CHECK(mip && mip.firstMipmapInTail==7 && !mip.tailSizeInBytes);
    desc.mipmapLevelCount=8;
    CHECK(![d newTextureWithDescriptor:desc]);
    desc.mipmapLevelCount=2;
    desc.textureType=MTLTextureType2DArray;
    CHECK([d newTextureWithDescriptor:desc]);
    desc.arrayLength=2;
    CHECK([d newTextureWithDescriptor:desc]);
    desc.arrayLength=1;
    desc.textureType=MTLTextureTypeCube;
    CHECK([d newTextureWithDescriptor:desc]);
    desc.pixelFormat=MTLPixelFormatRGBA32Float;
    CHECK(![d newTextureWithDescriptor:desc]);
    desc.pixelFormat=MTLPixelFormatRGBA8Unorm;
    desc.textureType=MTLTextureTypeCubeArray;
    desc.arrayLength=342;
    CHECK(![d newTextureWithDescriptor:desc]);
    desc.arrayLength=1;
    desc.textureType=MTLTextureTypeCube;
    desc.mipmapLevelCount=1;
    desc.height=63;
    CHECK(![d newTextureWithDescriptor:desc]);
    desc.height=64;
    auto cube=[d newTextureWithDescriptor:desc];
    CHECK(cube && cube.textureType==MTLTextureTypeCube && cube.arrayLength==1);
    desc.pixelFormat=MTLPixelFormatR32Float;
    CHECK(![d newTextureWithDescriptor:desc]);
    desc.pixelFormat=MTLPixelFormatRGBA8Unorm;
    desc.textureType=MTLTextureTypeCubeArray;
    desc.arrayLength=NSUIntegerMax;
    CHECK(![d newTextureWithDescriptor:desc]);
    auto heap=t.heap(MTLSparsePageSize16,2);
    MTL4UpdateSparseTextureMappingOperation ops[2]{};
    for (auto &op:ops) {
        op.mode=MTLSparseTextureMappingModeMap;
        op.textureRegion=MTLRegionMake2D(0,0,1,1);
    }
    ops[1].textureSlice=6;
    invalid([&] { [t.q updateTextureMappings:cube heap:heap operations:ops count:2]; });
    ops[1].textureSlice=0;
    ops[1].textureLevel=7;
    invalid([&] { [t.q updateTextureMappings:mip heap:heap operations:ops count:2]; });
    ops[1].textureLevel=6;
    ops[1].textureRegion.origin.x=1;
    invalid([&] { [t.q updateTextureMappings:mip heap:heap operations:ops count:2]; });
    MTL4CopySparseTextureMappingOperation copy{MTLRegionMake2D(0,0,1,1),0,0,MTLOriginMake(0,0,0),0,0};
    copy.destinationSlice=NSUIntegerMax;
    invalid([&] { [t.q copyTextureMappingsFromTexture:cube toTexture:cube operations:&copy count:1]; });
    copy.destinationSlice=0;
    copy.sourceLevel=NSUIntegerMax;
    invalid([&] { [t.q copyTextureMappingsFromTexture:mip toTexture:mip operations:&copy count:1]; });
    CHECK(!heap.usedSize);
    std::puts("PASS sparse mip and cube bounds, layer overflow, unsupported shapes and atomic rejection");
}

NSUInteger sparseFormatBytes(MTLPixelFormat format)
{
    switch (format) {
    case MTLPixelFormatRGBA32Float: return 16;
    case MTLPixelFormatRGBA16Unorm: case MTLPixelFormatRGBA16Float:
    case MTLPixelFormatRG32Float: case MTLPixelFormatRG32Uint: return 8;
    default: return 4;
    }
}

void imageCopies(Test &t,MTLPixelFormat format,MTLSparsePageSize size,const char *name)
{
    auto d=t.device;
    auto tile=[d sparseTileSizeWithTextureType:MTLTextureType2D pixelFormat:format sampleCount:1 sparsePageSize:size];
    auto page=[d sparseTileSizeInBytesForSparsePageSize:size];
    auto texel=sparseFormatBytes(format);
    CHECK(tile.width*tile.height*texel==page);
    const NSUInteger pitch=tile.width*texel;
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:tile.width height:tile.height mipmapped:NO];
    td.usage=MTLTextureUsageShaderRead;
    td.storageMode=MTLStorageModeShared;
    auto src=[d newTextureWithDescriptor:td],dst=[d newTextureWithDescriptor:td];
    td.usage=MTLTextureUsageUnknown;
    td.placementSparsePageSize=size;
    CHECK(![d newTextureWithDescriptor:td]);
    td.storageMode=MTLStorageModePrivate;
    auto a=[d newTextureWithDescriptor:td],b=[d newTextureWithDescriptor:td];
    td.usage=MTLTextureUsageShaderRead;
    auto sampled=[d newTextureWithDescriptor:td];
    CHECK(sampled && sampled.usage==MTLTextureUsageShaderRead && sampled.gpuResourceID._impl &&
          sampled.gpuResourceID._impl==sampled.gpuResourceID._impl && sampled.gpuResourceID._impl!=a.gpuResourceID._impl);
    for (auto flag:{MTLTextureUsageShaderWrite,MTLTextureUsageRenderTarget,MTLTextureUsagePixelFormatView}) {
        td.usage=MTLTextureUsageShaderRead|flag;
        CHECK(![d newTextureWithDescriptor:td]);
    }
    auto h=t.heap(size,2);
    auto readback=[d newBufferWithLength:page options:0];
    auto alias=[d newBufferWithLength:page options:MTLResourceStorageModePrivate placementSparsePageSize:size];
    CHECK(src && dst && a && b && h && readback && alias);
    auto resources=@[h,src,dst,a,b,readback,alias];
    std::vector<uint8_t> input(page),output(page);
    for (NSUInteger i=0;i<page;++i) input[i]=uint8_t(1+i%251);
    auto region=MTLRegionMake2D(0,0,tile.width,tile.height);
    [src replaceRegion:region mipmapLevel:0 withBytes:input.data() bytesPerRow:pitch];
    MTL4UpdateSparseTextureMappingOperation map{MTLSparseTextureMappingModeMap,MTLRegionMake2D(0,0,1,1),0,0,1};
    [t.q updateTextureMappings:a heap:h operations:&map count:1];
    map.heapOffset=0;
    [t.q updateTextureMappings:b heap:h operations:&map count:1];
    MTL4UpdateSparseBufferMappingOperation bufferMap{MTLSparseTextureMappingModeMap,{0,1},1};
    [t.q updateBufferMappings:alias heap:h operations:&bufferMap count:1];
    t.run(@[a,src],[&](auto e) { [e copyFromTexture:src toTexture:a]; },NO);
    t.run(resources,[&](auto e) { [e copyFromTexture:src toTexture:a]; });
    t.copy(resources,alias,readback,page);
    CHECK(!memcmp(readback.contents,input.data(),page));
    t.run(resources,[&](auto e) { [e copyFromTexture:a toTexture:b]; });
    t.run(resources,[&](auto e) {
        [e copyFromTexture:a sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(2,1,0)
                sourceSize:MTLSizeMake(tile.width-3,tile.height-1,1) toTexture:b destinationSlice:0
          destinationLevel:0 destinationOrigin:MTLOriginMake(1,0,0)];
    });
    t.run(resources,[&](auto e) { [e copyFromTexture:b toTexture:dst]; });
    [dst getBytes:output.data() bytesPerRow:pitch fromRegion:region mipmapLevel:0];
    for (NSUInteger y=0;y<tile.height;++y) for (NSUInteger x=0;x<tile.width;++x) {
        auto pos=pitch*y+x*texel;
        bool shifted=x>=1 && x<tile.width-2 && y<tile.height-1;
        CHECK(!memcmp(output.data()+pos,input.data()+pos+(shifted ? pitch+texel : 0),texel));
    }
    std::printf("PASS %s %lu KiB sparse, ordinary and region image blits, buffer alias and residency\n",
                name,page/1024);
}

void unsupportedFormats(Test &t)
{
    auto d=t.device;
    const MTLPixelFormat rejected[]={
        MTLPixelFormatR8Unorm,MTLPixelFormatR8Snorm,MTLPixelFormatR8Uint,MTLPixelFormatR8Sint,
        MTLPixelFormatRG8Unorm,MTLPixelFormatRG8Snorm,MTLPixelFormatRG8Uint,MTLPixelFormatRG8Sint,
        MTLPixelFormatR16Float,MTLPixelFormatR16Unorm,MTLPixelFormatR16Uint,MTLPixelFormatR16Sint,
        MTLPixelFormatRG16Sint,MTLPixelFormatR32Uint,MTLPixelFormatR32Sint,MTLPixelFormatRG32Sint,
        MTLPixelFormatRGB10A2Unorm,MTLPixelFormatRG11B10Float,
    };
    for (auto format:rejected) {
        auto tile=[d sparseTileSizeWithTextureType:MTLTextureType2D pixelFormat:format
                                       sampleCount:1 sparsePageSize:MTLSparsePageSize16];
        CHECK(!tile.width && !tile.height);
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:64 height:64 mipmapped:NO];
        td.storageMode=MTLStorageModePrivate;
        td.placementSparsePageSize=MTLSparsePageSize16;
        td.usage=MTLTextureUsageShaderRead;
        CHECK(![d newTextureWithDescriptor:td]);
    }
    std::puts("PASS clean rejection of 18 sparse formats absent from A840 layout or sparseShape");
}
}

int main()
{
    Events events;
    @autoreleasepool {
        Test t(events);
        for (auto size:{MTLSparsePageSize16,MTLSparsePageSize64,MTLSparsePageSize256})
            @autoreleasepool { buffers(t,size); }
        @autoreleasepool { invalidMappings(t); }
        @autoreleasepool { lifetime(t); }
        @autoreleasepool { textures(t); }
        @autoreleasepool { volumes(t); }
        @autoreleasepool { volumeMips(t); }
        @autoreleasepool { invalidShapes(t); }
        @autoreleasepool { imageCopies(t,MTLPixelFormatBGRA8Unorm,MTLSparsePageSize64,"BGRA8Unorm"); }
        @autoreleasepool { imageCopies(t,MTLPixelFormatRGBA8Unorm_sRGB,MTLSparsePageSize16,"RGBA8Unorm_sRGB"); }
        @autoreleasepool { imageCopies(t,MTLPixelFormatBGRA8Unorm_sRGB,MTLSparsePageSize64,"BGRA8Unorm_sRGB"); }
        @autoreleasepool { imageCopies(t,MTLPixelFormatRG16Unorm,MTLSparsePageSize16,"RG16Unorm"); }
        @autoreleasepool { imageCopies(t,MTLPixelFormatRG16Float,MTLSparsePageSize64,"RG16Float"); }
        @autoreleasepool { imageCopies(t,MTLPixelFormatRG16Uint,MTLSparsePageSize256,"RG16Uint"); }
        @autoreleasepool { imageCopies(t,MTLPixelFormatR32Float,MTLSparsePageSize16,"R32Float"); }
        @autoreleasepool { imageCopies(t,MTLPixelFormatRGBA16Unorm,MTLSparsePageSize64,"RGBA16Unorm"); }
        @autoreleasepool { imageCopies(t,MTLPixelFormatRGBA16Float,MTLSparsePageSize256,"RGBA16Float"); }
        @autoreleasepool { imageCopies(t,MTLPixelFormatRG32Float,MTLSparsePageSize16,"RG32Float"); }
        @autoreleasepool { imageCopies(t,MTLPixelFormatRG32Uint,MTLSparsePageSize64,"RG32Uint"); }
        @autoreleasepool { imageCopies(t,MTLPixelFormatRGBA32Float,MTLSparsePageSize256,"RGBA32Float"); }
        @autoreleasepool { unsupportedFormats(t); }
    }
    CHECK(events.waitForClose() && events.allocations==events.frees && events.maps==events.unmaps);
    std::printf("PASS sparse page lifetime and %u retired A840 copy batches\n",events.submissions);
}
