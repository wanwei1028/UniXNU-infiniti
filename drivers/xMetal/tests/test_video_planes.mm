// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalIOSurface.h"
#import "../xMetalLibrary.h"
#import "../xMetalRender.h"
#import "../RecordedWork.hpp"
#import <CoreVideo/CoreVideo.h>
#import <QuartzCore/CAMetalLayer.h>
#import <objc/runtime.h>
#include "TimelineChannel.hpp"
#include "../System/Video420.hpp"
#include <vector>
#include <cmath>
#include <algorithm>
#include <thread>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (VideoPlanesTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

#if !defined(XMETAL_DRIVER_BUNDLE)
static dispatch_semaphore_t videoBackingBound, videoBackingResume;
static std::atomic<bool> pauseVideoBacking{false};

@interface xMetalBuffer (VideoPublicationTest)
- (instancetype)initVideoPublicationWithDevice:(xMetalDevice *)device buffer:(std::unique_ptr<Buffer>)buffer
                                        options:(MTLResourceOptions)options;
@end
@implementation xMetalBuffer (VideoPublicationTest)
- (instancetype)initVideoPublicationWithDevice:(xMetalDevice *)device buffer:(std::unique_ptr<Buffer>)buffer
                                        options:(MTLResourceOptions)options
{
    if (pauseVideoBacking.exchange(false)) {
        dispatch_semaphore_signal(videoBackingBound);
        CHECK(!dispatch_semaphore_wait(videoBackingResume,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)));
    }
    return [self initVideoPublicationWithDevice:device buffer:std::move(buffer) options:options];
}
@end
#endif

@interface VideoFrameDrawable : NSObject <CAMetalDrawable>
@property(nonatomic, strong) id<MTLTexture> texture;
@property(nonatomic) unsigned forwards;
@end
@implementation VideoFrameDrawable
- (void)present { ++_forwards; }
- (void)presentAtTime:(CFTimeInterval)time { (void)time; CHECK(false); }
- (void)presentAfterMinimumDuration:(CFTimeInterval)time { (void)time; CHECK(false); }
- (void)addPresentedHandler:(MTLDrawablePresentedHandler)handler { (void)handler; CHECK(false); }
- (CFTimeInterval)presentedTime { CHECK(false); return 0; }
- (NSUInteger)drawableID { return uintptr_t((__bridge void *)self); }
- (CAMetalLayer *)layer { CHECK(false); return nil; }
@end

// CVMetalTextureCache queries the dimensions inherited from _MTLDevice
// in a bundle. The host-only xMetalDevice inherits from NSObject.
#if !defined(XMETAL_DRIVER_BUNDLE)
@implementation xMetalDevice (VideoCacheLimits)
- (NSUInteger)maxTextureWidth2D { return 16384; }
- (NSUInteger)maxTextureHeight2D { return 16384; }
@end
#endif

namespace {
constexpr unsigned full = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange;
constexpr unsigned limited = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
constexpr unsigned planar8 = kCVPixelFormatType_420YpCbCr8Planar;
constexpr size_t w = 360, h = 784;
enum class Shape { Compact, Padded, CoreVideo, Overlap, BadElement, BadDimensions };
static IOSurfaceRef make(unsigned format, Shape shape, size_t width = w, size_t height = h) CF_RETURNS_RETAINED
{
    if (shape == Shape::CoreVideo) {
        CVPixelBufferRef cv = nullptr;
        auto props = @{(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey:@{}};
        CHECK(!CVPixelBufferCreate(nullptr,width,height,format,(__bridge CFDictionaryRef)props,&cv));
        auto s = CVPixelBufferGetIOSurface(cv);
        CHECK(s);
        CFRetain(s);
        CVPixelBufferRelease(cv);
        return s;
    }
    // Synthetic layout only. The real host must supply both offsets and pitches.
    const bool padded = shape == Shape::Padded;
    const size_t start = padded ? 512 : 0, row = padded ? 448 : 368;
    const size_t chroma = shape == Shape::Overlap ? h*368-64 : start+h*368+(padded ? 256 : 0);
    const size_t total = start+h*368+(padded ? 256 : 0)+row*h/2;
    auto plane = [&](size_t i, size_t pitch, size_t offset) {
        return @{(__bridge NSString *)kIOSurfacePlaneWidth:@((w>>i)-(i && shape==Shape::BadDimensions)),
                 (__bridge NSString *)kIOSurfacePlaneHeight:@(h>>i),
                 (__bridge NSString *)kIOSurfacePlaneBytesPerElement:@(shape==Shape::BadElement ? 1 : 1+i),
                 (__bridge NSString *)kIOSurfacePlaneBytesPerRow:@(pitch),
                 (__bridge NSString *)kIOSurfacePlaneOffset:@(offset),
                 (__bridge NSString *)kIOSurfacePlaneSize:@(pitch*(h>>i))};
    };
    auto dict = @{(__bridge NSString *)kIOSurfaceWidth:@(w), (__bridge NSString *)kIOSurfaceHeight:@(h),
                  (__bridge NSString *)kIOSurfaceBytesPerElement:@1, (__bridge NSString *)kIOSurfaceBytesPerRow:@384,
                  (__bridge NSString *)kIOSurfaceAllocSize:@(total), (__bridge NSString *)kIOSurfacePixelFormat:@(format),
                  (__bridge NSString *)kIOSurfacePlaneInfo:@[plane(0,368,start),plane(1,row,chroma)]};
    return IOSurfaceCreate((__bridge CFDictionaryRef)dict);
}

uint8_t value(unsigned frame, unsigned p, size_t x, size_t y)
{
    return uint8_t(11+frame*17+p*63+(x&1)*37+3*x+7*y);
}

void produce(IOSurfaceRef s, unsigned frame)
{
    CHECK(!IOSurfaceLock(s,0,nullptr));
    for (unsigned p=0;p<2;++p) {
        const size_t row = IOSurfaceGetBytesPerRowOfPlane(s,p);
        auto *data = static_cast<uint8_t *>(IOSurfaceGetBaseAddressOfPlane(s,p));
        for (size_t y=0;y<(h>>p);++y) {
            for (size_t x=0;x<w;++x) data[y*row+x]=value(frame,p,x,y);
            std::memset(data+y*row+w,0xee,row-w);
        }
    }
    CHECK(!IOSurfaceUnlock(s,0,nullptr));
}

MTLTextureDescriptor *descriptor(unsigned p)
{
    auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:(p ? MTLPixelFormatRG8Unorm : MTLPixelFormatR8Unorm)
                                  width:w>>p height:h>>p mipmapped:NO];
    d.usage = MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModeShared;
    return d;
}

void negative(xMetalDevice *device, IOSurfaceRef surface)
{
    CHECK(![device newBufferWithIOSurface:surface]);
    for (unsigned p=0;p<2;++p) {
        auto d = descriptor(p);
        CHECK(![device newTextureWithDescriptor:d iosurface:surface plane:1-p]);
        CHECK(![device newTextureWithDescriptor:d iosurface:surface plane:2]);
        CHECK(![device newTextureWithDescriptor:d iosurface:surface plane:p slice:1]);
        --d.width;
        CHECK(![device newTextureWithDescriptor:d iosurface:surface plane:p]);
        ++d.width;
        d.hazardTrackingMode=MTLHazardTrackingModeUntracked;
        CHECK(![device newTextureWithDescriptor:d iosurface:surface plane:p]);
        d=descriptor(p);
        for (auto usage : {MTLTextureUsageShaderWrite, MTLTextureUsageRenderTarget, MTLTextureUsagePixelFormatView}) {
            d.usage = MTLTextureUsageShaderRead|usage;
            CHECK(![device newTextureWithDescriptor:d iosurface:surface plane:p]);
        }
        d=descriptor(p);
        d.pixelFormat=MTLPixelFormat(500);
        CHECK(![device newTextureWithDescriptor:d iosurface:surface plane:1]);
    }
}

static IOSurfaceRef makePaddedPlanar8(bool overlappingChroma = false) CF_RETURNS_RETAINED
{
    constexpr size_t width = 720, height = 1280;
    // The captured surface reports the aggregate geometry and luma pitch.
    // Select consistent chroma pitches and a prefix for a synthetic fixture.
    constexpr size_t lumaPitch = 768, chromaPitch = 416, lumaOffset = 64;
    constexpr size_t firstChroma = lumaOffset+lumaPitch*height;
    constexpr size_t secondChroma = firstChroma+chromaPitch*height/2;
    constexpr size_t bytes = secondChroma+chromaPitch*height/2;
    auto plane = [&](bool chroma, size_t offset) {
        const size_t row = chroma ? chromaPitch : lumaPitch;
        const size_t rows = chroma ? height/2 : height;
        return @{(__bridge NSString *)kIOSurfacePlaneWidth:@(chroma ? width/2 : width),
                 (__bridge NSString *)kIOSurfacePlaneHeight:@(rows),
                 (__bridge NSString *)kIOSurfacePlaneBytesPerElement:@1,
                 (__bridge NSString *)kIOSurfacePlaneBytesPerRow:@(row),
                 (__bridge NSString *)kIOSurfacePlaneOffset:@(offset),
                 (__bridge NSString *)kIOSurfacePlaneSize:@(row*rows)};
    };
    auto props = @{(__bridge NSString *)kIOSurfaceWidth:@(width),
                   (__bridge NSString *)kIOSurfaceHeight:@(height),
                   (__bridge NSString *)kIOSurfaceBytesPerElement:@1,
                   (__bridge NSString *)kIOSurfaceBytesPerRow:@1184,
                   (__bridge NSString *)kIOSurfaceAllocSize:@(bytes),
                   (__bridge NSString *)kIOSurfacePixelFormat:@(planar8),
                   (__bridge NSString *)kIOSurfacePlaneInfo:@[
                       plane(false,lumaOffset),plane(true,firstChroma),
                       plane(true,secondChroma-(overlappingChroma ? 64 : 0))]};
    return IOSurfaceCreate((__bridge CFDictionaryRef)props);
}

static void testPlanar8(id<MTLDevice> device, TimelineChannel *wire, IOSurfaceRef surface)
{
    CHECK(IOSurfaceGetPlaneCount(surface)==3);
    const size_t width = IOSurfaceGetWidth(surface), height = IOSurfaceGetHeight(surface);
    @autoreleasepool {
        id<MTLTexture> planes[3]{};
        for (unsigned p : {2,0,1}) {
            const auto planeWidth = p ? width/2 : width;
            const auto planeHeight = p ? height/2 : height;
            auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                          width:planeWidth height:planeHeight mipmapped:NO];
            d.storageMode = MTLStorageModeShared;
            d.usage = MTLTextureUsageUnknown;
            planes[p] = [device newTextureWithDescriptor:d iosurface:surface plane:p];
            CHECK(planes[p] && planes[p].iosurface==surface && planes[p].iosurfacePlane==p &&
                  planes[p].pixelFormat==MTLPixelFormatR8Unorm &&
                  planes[p].width==planeWidth && planes[p].height==planeHeight &&
                  d.usage==MTLTextureUsageUnknown);
            if (!wire) continue;
            auto texture = (xMetalTexture *)planes[p];
            CHECK(texture.usage==MTLTextureUsageShaderRead && !texture.buffer);
            d.usage = MTLTextureUsageShaderRead;
            auto alias = [(xMetalDevice *)device newTextureWithDescriptor:d iosurface:surface plane:p];
            CHECK(alias && alias.backing==texture.backing);
            CHECK(![device newTextureWithDescriptor:d iosurface:surface plane:3]);
            CHECK(![(xMetalDevice *)device newTextureWithDescriptor:d iosurface:surface plane:p slice:1]);
            --d.height;
            auto shortPlane = [device newTextureWithDescriptor:d iosurface:surface plane:p];
            CHECK(shortPlane && shortPlane.height == planeHeight-1 && shortPlane.width == planeWidth);
            d.height = planeHeight+1;
            CHECK(![device newTextureWithDescriptor:d iosurface:surface plane:p]);
            d.height = planeHeight;
            d.hazardTrackingMode = MTLHazardTrackingModeUntracked;
            CHECK(![device newTextureWithDescriptor:d iosurface:surface plane:p]);
            d.hazardTrackingMode = MTLHazardTrackingModeTracked;
            for (auto usage : {MTLTextureUsageShaderWrite,MTLTextureUsageRenderTarget,MTLTextureUsagePixelFormatView}) {
                d.usage = MTLTextureUsageShaderRead | usage;
                CHECK(![device newTextureWithDescriptor:d iosurface:surface plane:p]);
            }
            d.usage = MTLTextureUsageShaderRead;
            for (auto format : {MTLPixelFormatRG8Unorm,MTLPixelFormat(video420::combinedFormat)}) {
                d.pixelFormat = format;
                CHECK(![device newTextureWithDescriptor:d iosurface:surface plane:p]);
            }
            const uint8_t bad = 255;
            bool caught = false;
            @try { [texture replaceRegion:MTLRegionMake2D(0,0,1,1) mipmapLevel:0 withBytes:&bad bytesPerRow:1]; }
            @catch (NSException *exception) { caught = [exception.name isEqualToString:NSInvalidArgumentException]; }
            CHECK(caught);
        }
        if (wire) {
            CHECK(![(xMetalDevice *)device newBufferWithIOSurface:surface]);
            CHECK(!IOSurfaceGetUseCount(surface));
            for (unsigned p=1;p<3;++p)
                for (unsigned j=0;j<p;++j)
                    CHECK(((xMetalTexture *)planes[p]).backing!=((xMetalTexture *)planes[j]).backing);
        }
        for (unsigned frame : {1,2}) {
            CHECK(!IOSurfaceLock(surface,0,nullptr));
            for (unsigned p=0;p<3;++p) {
                const auto row = IOSurfaceGetBytesPerRowOfPlane(surface,p);
                const auto planeWidth = planes[p].width, planeHeight = planes[p].height;
                auto *data = static_cast<uint8_t *>(IOSurfaceGetBaseAddressOfPlane(surface,p));
                for (size_t y=0;y<planeHeight;++y) {
                    for (size_t x=0;x<planeWidth;++x) data[y*row+x]=value(frame,p,x,y);
                    std::memset(data+y*row+planeWidth,0xee,row-planeWidth);
                }
            }
            CHECK(!IOSurfaceUnlock(surface,0,nullptr));
            const auto seed = IOSurfaceGetSeed(surface);
            for (unsigned p=0;p<3;++p) {
                const auto planeWidth = planes[p].width, planeHeight = planes[p].height;
                const auto pitch = planeWidth+8;
                std::vector<uint8_t> pixels(pitch*planeHeight,0xcc);
                [planes[p] getBytes:pixels.data() bytesPerRow:pitch
                           fromRegion:MTLRegionMake2D(0,0,planeWidth,planeHeight) mipmapLevel:0];
                for (size_t y=0;y<planeHeight;++y)
                    for (size_t x=0;x<pitch;++x)
                        CHECK(pixels[y*pitch+x]==(x<planeWidth ? value(frame,p,x,y) : 0xcc));
                if (!wire) continue;
                auto texture = (xMetalTexture *)planes[p];
                const auto gpuPitch = texture.bytesPerRow;
                auto *gpu = wire->host.translate(texture.backing->gpuAddress(),gpuPitch*planeHeight,1);
                for (size_t y=0;y<planeHeight;++y)
                    for (size_t x=planeWidth;x<gpuPitch;++x) CHECK(gpu[y*gpuPitch+x]==0);
            }
            CHECK(IOSurfaceGetSeed(surface)==seed);
        }
    }
    if (wire) CHECK(!IOSurfaceGetUseCount(surface));
    puts("PASS y420 R8 planes, default descriptor usage, seed updates and row padding");
}

static void testP010Planes(id<MTLDevice> device, TimelineChannel *wire, unsigned format)
{
    constexpr size_t width = 720, height = 1280;
    IOSurfaceRef surface = make(format,Shape::CoreVideo,width,height);
    auto sample = [](unsigned frame,unsigned p,size_t x,size_t y) {
        return uint16_t(((173*frame+97*p+5*x+11*y)&1023)<<6);
    };
    @autoreleasepool {
        id<MTLTexture> planes[2]{};
        for (unsigned p : {1,0}) {
            const auto pixel = p ? MTLPixelFormatRG16Unorm : MTLPixelFormatR16Unorm;
            auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pixel
                                          width:width>>p height:height>>p mipmapped:NO];
            d.storageMode = MTLStorageModeShared;
            d.usage = MTLTextureUsageUnknown;
            planes[p] = [device newTextureWithDescriptor:d iosurface:surface plane:p];
            CHECK(planes[p] && planes[p].iosurface==surface && planes[p].iosurfacePlane==p &&
                  planes[p].pixelFormat==pixel && d.usage==MTLTextureUsageUnknown);
            if (!wire) continue;
            auto texture = (xMetalTexture *)planes[p];
            CHECK(texture.usage==MTLTextureUsageShaderRead && !texture.buffer);
            d.usage = MTLTextureUsageShaderRead;
            auto alias = [(xMetalDevice *)device newTextureWithDescriptor:d iosurface:surface plane:p];
            CHECK(alias && alias.backing==texture.backing);
            d.usage |= MTLTextureUsageShaderWrite;
            CHECK(![device newTextureWithDescriptor:d iosurface:surface plane:p]);
            d.usage = MTLTextureUsageShaderRead;
            d.pixelFormat = p ? MTLPixelFormatRG8Unorm : MTLPixelFormatR8Unorm;
            CHECK(![device newTextureWithDescriptor:d iosurface:surface plane:p]);
        }
        if (wire) {
            CHECK(!IOSurfaceGetUseCount(surface));
            auto transformed = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormat(video420::rgb10Format)
                                                    width:width height:height mipmapped:NO];
            transformed.storageMode = MTLStorageModeShared;
            transformed.usage = MTLTextureUsageShaderRead;
            CHECK(![device newTextureWithDescriptor:transformed iosurface:surface plane:0]);
        }
        for (unsigned frame : {1,2}) {
            CHECK(!IOSurfaceLock(surface,0,nullptr));
            for (unsigned p=0;p<2;++p) {
                const auto row = IOSurfaceGetBytesPerRowOfPlane(surface,p)/sizeof(uint16_t);
                auto *plane = static_cast<uint16_t *>(IOSurfaceGetBaseAddressOfPlane(surface,p));
                for (size_t y=0;y<(height>>p);++y) {
                    for (size_t x=0;x<width;++x) plane[y*row+x]=sample(frame,p,x,y);
                    std::fill(plane+y*row+width,plane+(y+1)*row,0xffff);
                }
            }
            CHECK(!IOSurfaceUnlock(surface,0,nullptr));
            const auto seed = IOSurfaceGetSeed(surface);
            constexpr size_t pitch = width+8;
            for (unsigned p=0;p<2;++p) {
                std::vector<uint16_t> pixels(pitch*(height>>p),0xaaaa);
                [planes[p] getBytes:pixels.data() bytesPerRow:pitch*sizeof(uint16_t)
                           fromRegion:MTLRegionMake2D(0,0,width>>p,height>>p) mipmapLevel:0];
                for (size_t y=0;y<(height>>p);++y)
                    for (size_t x=0;x<pitch;++x)
                        CHECK(pixels[y*pitch+x]==(x<width ? sample(frame,p,x,y) : 0xaaaa));
            }
            CHECK(IOSurfaceGetSeed(surface)==seed);
        }
    }
    if (wire) {
        CHECK(!IOSurfaceGetUseCount(surface));
        auto transformed = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormat(video420::rgb10Format)
                                                width:width height:height mipmapped:NO];
        transformed.storageMode = MTLStorageModeShared;
        transformed.usage = MTLTextureUsageShaderRead;
        CHECK([device newTextureWithDescriptor:transformed iosurface:surface plane:0]);
    }
    CFRelease(surface);
}

static void testVideoCache(id<MTLDevice> device, bool testCombinedViews)
{
    auto limit = @{(__bridge id)kCVPixelBufferPoolAllocationThresholdKey:@1};
    // macOS CoreVideo otherwise chooses Managed. The device uses Shared.
    auto attributes = @{(__bridge id)kCVMetalTextureStorageMode:@(MTLStorageModeShared)};
    for (unsigned format : {planar8, full, limited, unsigned(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange),
                           unsigned(kCVPixelFormatType_420YpCbCr10BiPlanarFullRange)}) @autoreleasepool {
        auto props = @{(__bridge id)kCVPixelBufferWidthKey:@720, (__bridge id)kCVPixelBufferHeightKey:@1280,
                       (__bridge id)kCVPixelBufferPixelFormatTypeKey:@(format),
                       (__bridge id)kCVPixelBufferIOSurfacePropertiesKey:@{}};
        CVPixelBufferPoolRef pool = nullptr;
        CHECK(!CVPixelBufferPoolCreate(nullptr,nullptr,(__bridge CFDictionaryRef)props,&pool));
        CVMetalTextureCacheRef cache = nullptr;
        CHECK(!CVMetalTextureCacheCreate(nullptr,nullptr,device,(__bridge CFDictionaryRef)attributes,&cache));
        const bool ten = format != planar8 && format != full && format != limited;
        const unsigned count = format == planar8 ? 3 : 2;
        IOSurfaceID first = 0;
        id<MTLTexture> retained[3]{};
        id<MTLTexture> combined=nil;
        for (unsigned frame=1;frame<=3;++frame) @autoreleasepool {
            CVPixelBufferRef pixel = nullptr;
            CHECK(!CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nullptr,pool,
                (__bridge CFDictionaryRef)limit,&pixel));
            auto surface = CVPixelBufferGetIOSurface(pixel);
            if (frame==1) first = IOSurfaceGetID(surface);
            CHECK(first && first==IOSurfaceGetID(surface));
            CHECK(!CVPixelBufferLockBaseAddress(pixel,0));
            for (unsigned p=0;p<count;++p) {
                auto ptr = CVPixelBufferGetBaseAddressOfPlane(pixel,p);
                std::memset(ptr,frame*23+p,CVPixelBufferGetBytesPerRowOfPlane(pixel,p));
            }
            CHECK(!CVPixelBufferUnlockBaseAddress(pixel,0));
            for (unsigned p=0;p<count;++p) {
                const auto fmt = ten ? (p ? MTLPixelFormatRG16Unorm : MTLPixelFormatR16Unorm)
                                     : (p && count==2 ? MTLPixelFormatRG8Unorm : MTLPixelFormatR8Unorm);
                CVMetalTextureRef ref = nullptr;
                CHECK(!CVMetalTextureCacheCreateTextureFromImage(nullptr,cache,pixel,nullptr,fmt,
                    CVPixelBufferGetWidthOfPlane(pixel,p),CVPixelBufferGetHeightOfPlane(pixel,p),p,&ref));
                auto texture = CVMetalTextureGetTexture(ref);
                CHECK(texture && texture.iosurface==surface && texture.iosurfacePlane==p);
                if (frame==1) retained[p]=texture;
                CFRelease(ref);
                uint8_t sample[4]{};
                [retained[p] getBytes:sample bytesPerRow:sizeof(sample)
                     fromRegion:MTLRegionMake2D(0,0,1,1) mipmapLevel:0];
                CHECK(sample[0]==frame*23+p);
            }
            if (frame==1 && testCombinedViews && (format==full || format==limited)) {
                auto d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormat(video420::combinedFormat)
                                              width:720 height:1280 mipmapped:NO];
                d.storageMode=MTLStorageModeShared;
                d.usage=MTLTextureUsageShaderRead;
                combined=[device newTextureWithDescriptor:d iosurface:surface plane:0];
                CHECK(combined && combined.iosurface==surface);
            }
            if (combined) CHECK(combined.iosurface==surface);
            CFRelease(pixel);
            CHECK(!IOSurfaceGetUseCount(surface));
        }
        CFRelease(cache);
        CFRelease(pool);
    }
    puts("PASS CoreVideo shared texture cache, five raw 420 formats, one-buffer pool and frame refresh");
}

static void testPlanarPool(id<MTLDevice> device, TimelineChannel *wire, id<MTLComputePipelineState> triplet,
                           id<MTLComputePipelineState> pair, bool cropped = false)
{
    constexpr size_t width = 720, height = 1280;
    const size_t physicalHeight = cropped ? height+2 : height;
    auto props = @{(__bridge id)kCVPixelBufferWidthKey:@(width), (__bridge id)kCVPixelBufferHeightKey:@(physicalHeight),
                   (__bridge id)kCVPixelBufferPixelFormatTypeKey:@(planar8),
                   (__bridge id)kCVPixelBufferIOSurfacePropertiesKey:@{}};
    auto limit = @{(__bridge id)kCVPixelBufferPoolAllocationThresholdKey:@1};
    CVPixelBufferPoolRef pool = nullptr;
    CHECK(!CVPixelBufferPoolCreate(nullptr,nullptr,(__bridge CFDictionaryRef)props,&pool));
    auto acquire = [&] {
        CVPixelBufferRef pixel = nullptr;
        CHECK(!CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nullptr,pool,(__bridge CFDictionaryRef)limit,&pixel));
        CHECK(pixel);
        return pixel;
    };
    auto first = acquire();
    auto surface = CVPixelBufferGetIOSurface(first);
    const auto surfaceID = IOSurfaceGetID(surface);
    id<MTLTexture> planes[3]{}, complete[3]{};
    for (unsigned p=0;p<3;++p) {
        auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                      width:p ? width/2 : width height:p ? height/2 : height mipmapped:NO];
        d.storageMode = MTLStorageModeShared;
        d.usage = MTLTextureUsageUnknown;
        MTLTextureDescriptor *fullView = [d copy];
        [fullView setHeight:IOSurfaceGetHeightOfPlane(surface,p)];
        // Cover both request orders on the same backing.
        if (cropped && p != 1) complete[p] = [device newTextureWithDescriptor:fullView iosurface:surface plane:p];
        planes[p] = [device newTextureWithDescriptor:d iosurface:surface plane:p];
        CHECK(planes[p] && planes[p].height == d.height && planes[p].iosurfacePlane == p);
        if (!cropped) continue;
        if (!complete[p]) complete[p] = [device newTextureWithDescriptor:fullView iosurface:surface plane:p];
        CHECK(complete[p] && complete[p].height == (p ? 641 : 1282));
        if (wire) {
            CHECK(((xMetalTexture *)complete[p]).backing == ((xMetalTexture *)planes[p]).backing);
            d.height = complete[p].height+1;
            CHECK(![device newTextureWithDescriptor:d iosurface:surface plane:p]);
            d.height = planes[p].height;
            --d.width;
            CHECK(![device newTextureWithDescriptor:d iosurface:surface plane:p]);
            uint8_t guard = 0x5a;
            bool caught = false;
            @try { [planes[p] getBytes:&guard bytesPerRow:1
                   fromRegion:MTLRegionMake2D(0,planes[p].height,1,1) mipmapLevel:0]; }
            @catch (NSException *e) { caught = [e.name isEqualToString:NSInvalidArgumentException]; }
            CHECK(caught && guard == 0x5a);
        }
    }
    CFRelease(first);

    auto update = [&](unsigned frame) {
        auto next = acquire();
        auto source = CVPixelBufferGetIOSurface(next);
        CHECK(IOSurfaceGetID(source)==surfaceID && IOSurfaceGetUseCount(source)==1);
        CHECK(!IOSurfaceLock(source,0,nullptr));
        for (unsigned p=0;p<3;++p) {
            auto *pixels = static_cast<uint8_t *>(IOSurfaceGetBaseAddressOfPlane(source,p));
            const auto pitch = IOSurfaceGetBytesPerRowOfPlane(source,p);
            for (size_t y=0;y<planes[p].height;++y)
                std::memset(pixels+y*pitch,value(frame,p,0,y),planes[p].width);
            if (cropped) for (size_t y=planes[p].height; y<complete[p].height; ++y)
                std::memset(pixels+y*pitch,0xf0+p,planes[p].width);
        }
        CHECK(!IOSurfaceUnlock(source,0,nullptr));
        CFRelease(next);
        CHECK(!IOSurfaceGetUseCount(surface));
    };
    auto readLast = [&](unsigned frame) {
        for (unsigned p=0;p<3;++p) {
            uint8_t got = 0;
            const auto x = planes[p].width-1, y = planes[p].height-1;
            [planes[p] getBytes:&got bytesPerRow:1 fromRegion:MTLRegionMake2D(x,y,1,1) mipmapLevel:0];
            CHECK(got==value(frame,p,0,y) && !IOSurfaceGetUseCount(surface));
            if (cropped) {
                [complete[p] getBytes:&got bytesPerRow:1 fromRegion:MTLRegionMake2D(x,y+1,1,1) mipmapLevel:0];
                CHECK(got==0xf0+p && !IOSurfaceGetUseCount(surface));
            }
        }
    };
    for (unsigned frame=1;frame<=4;++frame) {
        update(frame);
        readLast(frame);
    }
    if (wire) {
        auto queue = [device newCommandQueue];
        auto out = [device newBufferWithLength:32 options:MTLResourceStorageModeShared];
        auto sampler = [device newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
        unsigned stagedFrame = 4;
        auto originalInspector = std::exchange(wire->inspect,
            [&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &) {
                for (unsigned p=0;p<3;++p) {
                    auto t = (xMetalTexture *)planes[p];
                    const auto pitch = t.bytesPerRow;
                    const auto *pixels = host.translate(t.backing->gpuAddress(),pitch*t.height,1);
                    const auto y = t.height-1;
                    CHECK(pixels[y*pitch+t.width-1]==value(stagedFrame,p,0,y));
                    CHECK(pixels[y*pitch+t.width]==0);
                }
            });
        auto encode = [&](bool split) {
            auto cmd = [queue commandBuffer];
            auto enc = [cmd computeCommandEncoder];
            [enc setComputePipelineState:split ? pair : triplet];
            [enc setBuffer:out offset:0 atIndex:0];
            [enc setSamplerState:sampler atIndex:0];
            if (split) {
                [enc setTexture:planes[0] atIndex:0];
                for (unsigned p : {1,2}) {
                    [enc setTexture:planes[p] atIndex:1];
                    [enc dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(2,1,1)];
                }
            } else {
                for (unsigned p=0;p<3;++p) [enc setTexture:planes[p] atIndex:p];
                [enc dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(2,1,1)];
            }
            [enc endEncoding];
            return cmd;
        };
        for (unsigned frame : {4,5}) {
            stagedFrame = frame;
            const bool split = frame == 5;
            auto cmd = encode(split);
            auto scheduled = dispatch_semaphore_create(0);
            [cmd addScheduledHandler:^(id<MTLCommandBuffer>) {
                CHECK(!IOSurfaceGetUseCount(surface));
                dispatch_semaphore_signal(scheduled);
            }];
            auto initial = wire->snapshot();
            [cmd commit];
            wire->await(initial.submissions+1,initial.waits+1);
            if (split) {
                // The first physical job has issued. Keep the producer's
                // frame available until the remaining job has its snapshot.
                CVPixelBufferRef blocked = nullptr;
                CHECK(IOSurfaceGetUseCount(surface)>0);
                CHECK(CVPixelBufferPoolCreatePixelBufferWithAuxAttributes(nullptr,pool,
                    (__bridge CFDictionaryRef)limit,&blocked)==kCVReturnWouldExceedAllocationThreshold && !blocked);
                wire->allow(1);
                wire->await(initial.submissions+2,initial.waits+2);
            }
            CHECK(!dispatch_semaphore_wait(scheduled,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)));
            update(frame+1);
            wire->allow(1);
            [cmd waitUntilCompleted];
            if (cmd.error) NSLog(@"%@",cmd.error);
            CHECK(cmd.status==MTLCommandBufferStatusCompleted);
            readLast(frame+1);
        }
        auto rejected = encode(false);
        wire->rejectSubmission(kIOReturnAborted);
        [rejected commit];
        [rejected waitUntilCompleted];
        CHECK(rejected.status==MTLCommandBufferStatusError && !IOSurfaceGetUseCount(surface));
        update(7);
        wire->inspect = std::move(originalInspector);
    }
    CFRelease(pool);
    // The pool has dropped its reference. Cached Metal views still own
    // the IOSurface and can snapshot its final contents.
    readLast(wire ? 7 : 4);
    puts(cropped ? "PASS y420 full and cropped read-only aliases, pool reuse, and bottom-row bounds" :
                   "PASS y420 pool reuse, cached views and in-flight staging snapshots");
}

// Independent reference for the fixed-point NV12 reconstruction. Chroma
// samples are centered between luma pixels. Select the neighboring sample
// toward the corner and replicate boundary values at the image edges.
std::array<float,4> expected(unsigned format,unsigned matrix,unsigned frame,size_t x,size_t y,
                             size_t width = w,size_t height = h)
{
    constexpr int k[2][3][6]={
        {{-9,13123,-3218,-6686,16591,9},{-1,14743,-1753,-4383,17373,1},{0,13806,-1540,-5349,17614,-1}},
        {{-8,11483,-2816,-5850,14518,8},{-1,12900,-1534,-3835,15201,1},{0,12080,-1348,-4680,15412,-1}}
    };
    const auto &c=k[format==full][matrix];
    auto component=[&](unsigned channel) {
        int sum=0;
        for(unsigned i=0;i<4;++i) {
            const auto px=std::clamp(int(x/2)+(i&1?(x&1?1:-1):0),0,int((width+1)/2)-1);
            const auto py=std::clamp(int(y/2)+(i&2?(y&1?1:-1):0),0,int((height+1)/2)-1);
            sum+=(i==0?9:i==3?1:3)*value(frame,1,2*px+channel,py);
        }
        return 4*((sum+8)/16-128);
    };
    const int u=component(0),v=component(1),l=value(frame,0,x,y);
    const int base=format==full ? 256*((l*32768+127)/255) : 9576*(4*l-64);
    std::array<float,4> color{0,0,0,1};
    for(unsigned j=0;j<3;++j)
        color[j]=float(std::clamp((base+c[2*j]*u+c[2*j+1]*v+2048)/4096,0,2048))/2048.f;
    return color;
}

static void testOddVideo(id<MTLDevice> device,size_t width)
{
    constexpr size_t height = 131;
    auto surface=make(full,Shape::CoreVideo,width,height);
    const size_t chromaWidth=(width+1)/2, chromaHeight=66;
    CHECK(IOSurfaceGetWidthOfPlane(surface,1)==chromaWidth);
    CHECK(IOSurfaceGetHeightOfPlane(surface,1)==chromaHeight);
    CHECK(!IOSurfaceLock(surface,0,nullptr));
    const size_t lumaPitch=IOSurfaceGetBytesPerRowOfPlane(surface,0);
    const size_t chromaPitch=IOSurfaceGetBytesPerRowOfPlane(surface,1);
    auto luma=static_cast<uint8_t *>(IOSurfaceGetBaseAddressOfPlane(surface,0));
    auto chroma=static_cast<uint8_t *>(IOSurfaceGetBaseAddressOfPlane(surface,1));
    for (size_t y=0;y<height;++y)
        for (size_t x=0;x<width;++x) luma[y*lumaPitch+x]=value(0,0,x,y);
    for (size_t y=0;y<chromaHeight;++y)
        for (size_t x=0;x<2*chromaWidth;++x) chroma[y*chromaPitch+x]=value(0,1,x,y);

    const size_t pitch=width*8+8;
    std::vector<uint8_t> packed(pitch*height,0x6a);
    CHECK(video420::convert(video420::transform(true,video420::Matrix::BT601),
          luma,lumaPitch,chroma,chromaPitch,width,height,packed.data(),pitch)==1);
    CHECK(!IOSurfaceUnlock(surface,0,nullptr));
    for (size_t y=0;y<height;++y) {
        auto row=reinterpret_cast<const _Float16 *>(packed.data()+y*pitch);
        for (size_t x=0;x<width;++x) {
            const auto want=expected(full,0,0,x,y,width,height);
            for (size_t c=0;c<4;++c) CHECK(float(row[4*x+c])==want[c]);
        }
        for (size_t x=width*8;x<pitch;++x) CHECK(packed[y*pitch+x]==0x6a);
    }
    @autoreleasepool {
        auto d=descriptor(1);
        d.width=chromaWidth;
        d.height=chromaHeight;
        auto plane=[device newTextureWithDescriptor:d iosurface:surface plane:1];
        CHECK(plane && plane.width==chromaWidth && plane.height==chromaHeight);
        uint8_t last[2]{};
        [plane getBytes:last bytesPerRow:sizeof(last)
            fromRegion:MTLRegionMake2D(chromaWidth-1,chromaHeight-1,1,1) mipmapLevel:0];
        CHECK(last[0]==value(0,1,2*(chromaWidth-1),chromaHeight-1));
        CHECK(last[1]==value(0,1,2*(chromaWidth-1)+1,chromaHeight-1));
    }
    CFRelease(surface);
    @autoreleasepool {
        // Use a separate surface while the driver's plane lease is retiring.
        auto combinedSurface=make(full,Shape::CoreVideo,width,height);
        auto d=descriptor(0);
        d.width=width;
        d.height=height;
        d.pixelFormat=MTLPixelFormat(video420::combinedFormat);
        auto combined=[device newTextureWithDescriptor:d iosurface:combinedSurface plane:0];
        CHECK(combined && combined.width==width && combined.height==height);
        CFRelease(combinedSurface);
    }
}

// Compare every component and untouched padding. 2772/4 = 693:
// odd stripe boundaries exercise chroma reads on both sides of each cut.
static void testVideoRows(size_t width,size_t height,size_t row,size_t pitch,unsigned parts)
{
    std::vector<uint8_t> y(row*height),uv(row*height/2);
    std::vector<uint8_t> serial(pitch*height,0xcd),actual(serial);
    for (size_t i=0;i<y.size();++i) y[i]=uint8_t(71*i+(i>>7));
    for (size_t i=0;i<uv.size();++i) uv[i]=uint8_t(53*i+(i>>6));
    using video420::Matrix;
    VideoUploadTiming totals{};
    for (bool range : {true,false}) for (auto m : {Matrix::BT601,Matrix::BT709,Matrix::BT2020}) {
        const auto t=video420::transform(range,m);
        video420::convertRows(t,y.data(),row,uv.data(),row,width,height,serial.data(),pitch,0,height);
        std::fill(actual.begin(),actual.end(),0xcd);
        const auto n=video420::convert(t,y.data(),row,uv.data(),row,width,height,actual.data(),pitch);
        CHECK(n==parts && actual==serial);
        totals.record(11,width,height,n);
    }
    CHECK(totals.pixels==6*width*height && totals.conversions==6 && totals.elapsed==66);
    CHECK(totals.parallel==(parts>1 ? 6u : 0u));
}

// Independently evaluate the measured Apple fixed-point matrix with one
// interleaved CbCr pair for each luma pixel. No 4:2:0 reconstruction.
std::array<float,4> expected444(bool fullRange,unsigned matrix,unsigned frame,size_t x,size_t y)
{
    constexpr int c[2][3][6]={
        {{-9,13123,-3218,-6686,16591,9},{-1,14743,-1753,-4383,17373,1},{0,13806,-1540,-5349,17614,-1}},
        {{-8,11483,-2816,-5850,14518,8},{-1,12900,-1534,-3835,15201,1},{0,12080,-1348,-4680,15412,-1}}
    };
    const int l=value(frame,0,x,y),u=4*(int(value(frame,1,2*x,y))-128),v=4*(int(value(frame,1,2*x+1,y))-128);
    const int base=fullRange ? 256*((l*32768+127)/255) : 9576*(4*l-64);
    const auto &coeff=c[fullRange][matrix];
    std::array<float,4> result{0,0,0,1};
    for (unsigned i=0;i<3;++i)
        result[i]=float(std::clamp((base+u*coeff[2*i]+v*coeff[2*i+1]+2048)/4096,0,2048))/2048.f;
    return result;
}

struct Trace {
    bool combined=false;
    unsigned format=0,matrix=0,converted=0;
    size_t width=w,height=h;
    uint64_t gpu[2]{};
    size_t pitch[2]{};
    unsigned frame=0,launches=0;
    std::map<unsigned,uint32_t> regs;
    void inspect(HostChannel &host,uint64_t address,size_t words,unsigned depth=0)
    {
        CHECK(depth<3 && words && words<=0xfffff);
        if (!depth) regs.clear();
        auto *p=reinterpret_cast<const uint32_t *>(host.translate(address,4*words,1));
        for (size_t i=0;i<words;) {
            const auto hdr=p[i++],type=hdr>>28,n=hdr&(type==4 ? 127u : 16383u);
            CHECK((type==4 || type==7) && i+n<=words);
            if (type==4) {
                const auto reg=(hdr>>8)&0x3ffff;
                for (unsigned j=0;j<n;++j) regs[reg+j]=p[i+j];
            } else if (((hdr>>16)&127)==0x3f) {
                CHECK(n==3);
                inspect(host,p[i]|(uint64_t(p[i+1])<<32),p[i+2],depth+1);
            } else if (((hdr>>16)&127)==0x33) {
                if (combined) {
                    CHECK(regs.at(0xa9ba)==1);
                    const auto addr=regs.at(0xa9e6)|(uint64_t(regs.at(0xa9e7))<<32);
                    auto *d=reinterpret_cast<const uint32_t *>(host.translate(addr,64,1));
                    CHECK(gpu[0]==(d[0]|(uint64_t(d[1]&0x1ffffu)<<32)) && d[2]==(width|(height<<15)));
                    CHECK((d[3]&255)==0x62 && (d[6]&0xffffff)==pitch[0]*8);
                    auto *data=host.translate(gpu[0],pitch[0]*height,1);
                    const bool full444=format==kCVPixelFormatType_444YpCbCr8BiPlanarFullRange;
                    const bool video444=format==kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange;
                    for(size_t y=0;y<height;y+=full444 || video444 ? 1 : 13) {
                        auto *row=reinterpret_cast<const _Float16 *>(data+pitch[0]*y);
                        for(size_t x=0;x<width;++x) {
                            const auto want=full444 || video444 ? expected444(full444,matrix,frame,x,y) :
                                expected(format,matrix,frame,x,y);
                            for(unsigned c=0;c<4;++c) CHECK(float(row[4*x+c])==want[c]);
                        }
                        for(size_t x=width*8;x<pitch[0];++x) CHECK(data[y*pitch[0]+x]==0);
                    }
                    ++converted;
                    i+=n;
                    continue;
                }
                CHECK(regs.at(0xa9ba)==2 && gpu[0] && gpu[1] && gpu[0]!=gpu[1]);
                const auto addr=regs.at(0xa9e6)|(uint64_t(regs.at(0xa9e7))<<32);
                auto *d=reinterpret_cast<const uint32_t *>(host.translate(addr,128,1));
                for (unsigned k=0;k<2;++k,d+=16) {
                    CHECK(gpu[k]==(d[0]|(uint64_t(d[1]&0x1ffffu)<<32)));
                    auto *data=reinterpret_cast<const uint8_t *>(host.translate(gpu[k],pitch[k]*(h>>k),1));
                    for (size_t y=0;y<(h>>k);++y) for (size_t x=0;x<pitch[k];++x)
                        CHECK(data[y*pitch[k]+x]==(x<w ? value(frame,k,x,y) : 0));
                }
                ++launches;
            }
            i+=n;
        }
    }
};

void testPair(id<MTLDevice> device, id<MTLComputePipelineState> pipeline, IOSurfaceRef surface,
              Trace *trace, TimelineChannel *wire)
{
    auto queue=[device newCommandQueue];
    auto out=[device newBufferWithLength:32 options:MTLResourceStorageModeShared];
    auto desc=[MTLSamplerDescriptor new];
    desc.sAddressMode=desc.tAddressMode=MTLSamplerAddressModeClampToEdge;
    auto sampler=[device newSamplerStateWithDescriptor:desc];
    CHECK(queue && out && sampler);
    id<MTLTexture> plane[2]{};
    produce(surface,0);
    for (unsigned i=0;i<2;++i) {
        const unsigned p=1-i;
        auto d=descriptor(p);
        plane[p]=[device newTextureWithDescriptor:d iosurface:surface plane:p];
        CHECK(plane[p] && plane[p].iosurface==surface && plane[p].iosurfacePlane==p &&
              plane[p].width==d.width && plane[p].height==d.height && plane[p].pixelFormat==d.pixelFormat);
        if (trace) {
            auto t=(xMetalTexture *)plane[p];
            auto alias=[(xMetalDevice *)device newTextureWithDescriptor:d iosurface:surface plane:p];
            CHECK(alias && alias.backing==t.backing && !plane[p].buffer);
            trace->gpu[p]=t.backing->gpuAddress();
            trace->pitch[p]=t.bytesPerRow;
            CHECK(t.bytesPerRow>=w && !(t.bytesPerRow&63) && t.backing->length()==t.bytesPerRow*(h>>p));
            uint8_t bad[2]={1,2};
            bool caught=false;
            @try { [t replaceRegion:MTLRegionMake2D(0,0,1,1) mipmapLevel:0 withBytes:bad bytesPerRow:2]; }
            @catch (NSException *exception) { caught=[exception.name isEqualToString:NSInvalidArgumentException]; }
            CHECK(caught);
        }
    }
    if (trace) CHECK(!IOSurfaceGetUseCount(surface));
    for (unsigned frame=1;frame<=2;++frame) @autoreleasepool {
        auto cmd=[queue commandBuffer];
        auto cs=[cmd computeCommandEncoder];
        [cs setComputePipelineState:pipeline];
        for (unsigned p=0;p<2;++p) [cs setTexture:plane[p] atIndex:p];
        [cs setBuffer:out offset:0 atIndex:0];
        [cs setSamplerState:sampler atIndex:0];
        [cs dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(2,1,1)];
        [cs endEncoding];
        produce(surface,frame);
        auto seed=IOSurfaceGetSeed(surface);
        for (unsigned p=0;p<2;++p) {
            std::vector<uint8_t> pixels((w+8)*(h>>p),0xcc);
            [plane[p] getBytes:pixels.data() bytesPerRow:w+8 fromRegion:MTLRegionMake2D(0,0,w>>p,h>>p) mipmapLevel:0];
            for (size_t y=0;y<(h>>p);++y) for (size_t x=0;x<w+8;++x)
                CHECK(pixels[y*(w+8)+x]==(x<w ? value(frame,p,x,y) : 0xcc));
        }
        if (trace) trace->frame=frame;
        if (frame==2) plane[0]=plane[1]=nil;
        // The channel also carries the earlier YUV and combined-plane jobs.
        // Trace::launches counts only planePair dispatches at retirement.
        const auto initial = wire ? wire->snapshot() : Events{};
        [cmd commit];
        if (wire) {
            wire->await(initial.submissions+1, initial.waits+1);
            CHECK(!IOSurfaceGetUseCount(surface));
            wire->allow(1);
        }
        [cmd waitUntilCompleted];
        if (cmd.error) NSLog(@"%@",cmd.error);
        CHECK(cmd.status==MTLCommandBufferStatusCompleted && IOSurfaceGetSeed(surface)==seed);
        if (!trace) {
            auto *f=static_cast<const float *>(out.contents);
            for (unsigned end=0;end<2;++end) for (unsigned channel=0;channel<3;++channel) {
                auto p=unsigned(channel!=0);
                auto x=end ? w-(1+p) : 0;
                auto y=end ? (h>>p)-1 : 0;
                CHECK(std::abs(f[4*end+channel]*255.f-value(frame,p,x+(channel==2),y))<0.01f);
            }
        }
    }
}
void testCombined(id<MTLDevice> device,id<MTLComputePipelineState> pipeline,IOSurfaceRef surface,
                  Trace *trace,TimelineChannel *wire)
{
    auto queue=[device newCommandQueue];
    auto out=[device newBufferWithLength:256*16 options:MTLResourceStorageModeShared];
    auto sd=[MTLSamplerDescriptor new];
    sd.sAddressMode=sd.tAddressMode=MTLSamplerAddressModeClampToEdge;
    auto sampler=[device newSamplerStateWithDescriptor:sd];
    sd.minFilter=sd.magFilter=MTLSamplerMinMagFilterLinear;
    auto linear=[device newSamplerStateWithDescriptor:sd];
    CHECK(sampler && linear);
    auto d=descriptor(0);
    d.pixelFormat=MTLPixelFormat(500);
    auto format=IOSurfaceGetPixelFormat(surface);
    const auto key=CFSTR("IOSurfaceYCbCrMatrix");
    if (trace) {
        IOSurfaceSetValue(surface,key,kCVImageBufferYCbCrMatrix_SMPTE_240M_1995);
        CHECK(![device newTextureWithDescriptor:d iosurface:surface plane:0]);
        IOSurfaceRemoveValue(surface,key);
        IOSurfaceSetValue(surface,CFSTR("IOSurfaceChromaLocationTopField"),CFSTR("Left"));
        CHECK(![device newTextureWithDescriptor:d iosurface:surface plane:0]);
        IOSurfaceRemoveValue(surface,CFSTR("IOSurfaceChromaLocationTopField"));
        CHECK(![device newTextureWithDescriptor:d iosurface:surface plane:1]);
        for (auto usage:{MTLTextureUsageShaderWrite,MTLTextureUsageRenderTarget,MTLTextureUsagePixelFormatView}) {
            d.usage=MTLTextureUsageShaderRead|usage;
            CHECK(![device newTextureWithDescriptor:d iosurface:surface plane:0]);
        }
        d.usage=MTLTextureUsageShaderRead;
    }
    id<MTLTexture> input=nil;
    for(unsigned j=0;j<5;++j) @autoreleasepool {
        const unsigned matrix=j<2?0:j==2?1:2;
        const unsigned frame=j==4?2:1;
        if (j==2) IOSurfaceSetValue(surface,key,kCVImageBufferYCbCrMatrix_ITU_R_709_2);
        if (j==3) IOSurfaceSetValue(surface,key,kCVImageBufferYCbCrMatrix_ITU_R_2020);
        if (!input || !trace) input=[device newTextureWithDescriptor:d iosurface:surface plane:0];
        CHECK(input && input.pixelFormat==500 && input.iosurfacePlane==0 && input.iosurface==surface);
        if (trace) {
            auto t=(xMetalTexture *)input;
            auto duplicate=[(xMetalDevice *)device newTextureWithDescriptor:d iosurface:surface plane:0];
            CHECK(duplicate && duplicate.backing==t.backing && t.bytesPerRow==2944);
            for (unsigned p=0;p<2;++p) {
                auto raw=[(xMetalDevice *)device newTextureWithDescriptor:descriptor(p) iosurface:surface plane:p];
                CHECK(raw && raw.backing!=t.backing);
            }
            CHECK(![input newTextureViewWithPixelFormat:MTLPixelFormatRGBA16Float]);
            trace->combined=true;
            trace->gpu[0]=t.backing->gpuAddress();
            trace->pitch[0]=t.bytesPerRow;
            trace->frame=frame;
            trace->matrix=matrix;
            trace->format=format;
            wire->allow(1);
        }
        auto cmd=[queue commandBuffer];
        auto cs=[cmd computeCommandEncoder];
        [cs setComputePipelineState:pipeline];
        [cs setTexture:input atIndex:0];
        [cs setSamplerState:j==1 ? linear : sampler atIndex:0];
        [cs setBuffer:out offset:0 atIndex:0];
        [cs dispatchThreadgroups:MTLSizeMake(8,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
        [cs endEncoding];
        if (!j || j==4) produce(surface,frame);
        const auto seed=IOSurfaceGetSeed(surface);
        [cmd commit];
        [cmd waitUntilCompleted];
        if (cmd.error) NSLog(@"%@",cmd.error);
        CHECK(cmd.status==MTLCommandBufferStatusCompleted && IOSurfaceGetSeed(surface)==seed);
        if (!trace) {
            auto *f=static_cast<const float *>(out.contents);
            for(unsigned i=0;i<256;++i) {
                auto want=expected(format,matrix,frame,i%16,i/16);
                for(unsigned c=0;c<4;++c) CHECK(f[4*i+c]==want[c]);
            }
        }
    }
    if (trace) trace->combined=false;
}
static IOSurfaceRef makeVideo444(unsigned format, bool badSubsampling = false, bool halfChroma = false) CF_RETURNS_RETAINED
{
    constexpr size_t width=352,height=352,yPitch=384,uvPitch=768,prefix=64;
    constexpr size_t uvOffset=prefix+yPitch*height+128;
    auto plane=[&](size_t extent,size_t element,size_t pitch,size_t offset) {
        return @{(__bridge NSString *)kIOSurfacePlaneWidth:@(extent),
                 (__bridge NSString *)kIOSurfacePlaneHeight:@(extent),
                 (__bridge NSString *)kIOSurfacePlaneBytesPerElement:@(element),
                 (__bridge NSString *)kIOSurfacePlaneBytesPerRow:@(pitch),
                 (__bridge NSString *)kIOSurfacePlaneOffset:@(offset),
                 (__bridge NSString *)kIOSurfacePlaneSize:@(pitch*extent)};
    };
    auto dict=@{(__bridge NSString *)kIOSurfaceWidth:@(width),(__bridge NSString *)kIOSurfaceHeight:@(height),
                 (__bridge NSString *)kIOSurfaceBytesPerElement:@1,(__bridge NSString *)kIOSurfaceBytesPerRow:@(yPitch),
                 (__bridge NSString *)kIOSurfaceAllocSize:@(uvOffset+uvPitch*height),
                 (__bridge NSString *)kIOSurfacePixelFormat:@(format),
                 (__bridge NSString *)kIOSurfaceSubsampling:@(badSubsampling ? kIOSurfaceSubsampling420 :
                                                            kIOSurfaceSubsamplingNone),
                 (__bridge NSString *)kIOSurfacePlaneInfo:@[plane(width,1,yPitch,prefix),
                     plane(halfChroma ? width/2 : width,2,uvPitch,uvOffset)]};
    return IOSurfaceCreate((__bridge CFDictionaryRef)dict);
}

static void testVideo444(id<MTLDevice> device,id<MTLComputePipelineState> pipeline,Trace *trace,
                         TimelineChannel *wire,unsigned format,bool compact)
{
    constexpr unsigned pixel=503;
    static_assert(video420::combined444Format==pixel);
    const bool fullRange=format==kCVPixelFormatType_444YpCbCr8BiPlanarFullRange;
    const size_t width=compact ? 17 : 352,height=compact ? 13 : 352;
    auto s=compact ? make(format,Shape::CoreVideo,width,height) : makeVideo444(format);
    CHECK(s && IOSurfaceGetSubsampling(s)==kIOSurfaceSubsamplingNone && IOSurfaceGetPlaneCount(s)==2);
    if (!compact) CHECK(IOSurfaceGetBytesPerRow(s)==384 && IOSurfaceGetBytesPerRowOfPlane(s,1)==768);
    auto d=descriptor(0);
    d.width=width;
    d.height=height;
    d.pixelFormat=MTLPixelFormat(pixel);
    auto produce444=[&](unsigned frame) {
        CHECK(!IOSurfaceLock(s,0,nullptr));
        for (size_t p=0;p<2;++p) {
            CHECK(IOSurfaceGetWidthOfPlane(s,p)==width && IOSurfaceGetHeightOfPlane(s,p)==height);
            auto *pixels=static_cast<uint8_t *>(IOSurfaceGetBaseAddressOfPlane(s,p));
            const auto pitch=IOSurfaceGetBytesPerRowOfPlane(s,p);
            for (size_t y=0;y<height;++y) {
                for (size_t x=0;x<width*(1+p);++x) pixels[y*pitch+x]=value(frame,unsigned(p),x,y);
                std::memset(pixels+y*pitch+width*(1+p),0x9c,pitch-width*(1+p));
            }
        }
        CHECK(!IOSurfaceUnlock(s,0,nullptr));
    };
    produce444(0);
    @autoreleasepool {
        MTLTextureDescriptor *luma=[d copy],*chroma=[d copy];
        luma.pixelFormat=MTLPixelFormatR8Unorm;
        chroma.pixelFormat=MTLPixelFormatRG8Unorm;
        auto y=[device newTextureWithDescriptor:luma iosurface:s plane:0];
        auto uv=[device newTextureWithDescriptor:chroma iosurface:s plane:1];
        CHECK(y && uv && uv.width==width && uv.height==height && uv.iosurfacePlane==1);
        uint8_t codes[2]={0,0};
        auto region=MTLRegionMake2D(width-1,height-1,1,1);
        [y getBytes:codes bytesPerRow:1 fromRegion:region mipmapLevel:0];
        CHECK(codes[0]==value(0,0,width-1,height-1));
        [uv getBytes:codes bytesPerRow:2 fromRegion:region mipmapLevel:0];
        CHECK(codes[0]==value(0,1,2*(width-1),height-1) && codes[1]==value(0,1,2*(width-1)+1,height-1));
        if (trace) {
            chroma.width=(width+1)/2;
            chroma.height=(height+1)/2;
            CHECK(![device newTextureWithDescriptor:chroma iosurface:s plane:1]);
        }
    }
    const auto matrixKey=CFSTR("IOSurfaceYCbCrMatrix");
    IOSurfaceSetValue(s,CFSTR("IOSurfaceChromaLocationTopField"),CFSTR("Left"));
    if (trace) {
        MTLTextureDescriptor *cross=[d copy];
        cross.pixelFormat=MTLPixelFormat(500);
        CHECK(![device newTextureWithDescriptor:cross iosurface:s plane:0]);
        auto half=make(full,Shape::CoreVideo,width,height);
        CHECK(![device newTextureWithDescriptor:d iosurface:half plane:0]);
        CFRelease(half);
        CHECK(![device newTextureWithDescriptor:d iosurface:s plane:1]);
        CHECK(![(xMetalDevice *)device newBufferWithIOSurface:s]);
        for (auto usage:{MTLTextureUsageShaderWrite,MTLTextureUsageRenderTarget,MTLTextureUsagePixelFormatView}) {
            d.usage=MTLTextureUsageShaderRead|usage;
            CHECK(![device newTextureWithDescriptor:d iosurface:s plane:0]);
        }
        d.usage=MTLTextureUsageShaderRead;
    }
    auto sd=[MTLSamplerDescriptor new];
    sd.sAddressMode=sd.tAddressMode=MTLSamplerAddressModeClampToEdge;
    auto point=[device newSamplerStateWithDescriptor:sd];
    sd.minFilter=sd.magFilter=MTLSamplerMinMagFilterLinear;
    auto linear=[device newSamplerStateWithDescriptor:sd];
    auto queue=[device newCommandQueue];
    auto out=[device newBufferWithLength:width*height*32 options:MTLResourceStorageModeShared];
    CHECK(queue && out && point && linear);
    id<MTLTexture> input=nil;
    for (unsigned j=0;j<5;++j) @autoreleasepool {
        const unsigned frame=j==4 ? 2 : 1;
        const unsigned matrix=j<2 ? 0 : j<4 ? 1 : 2;
        const auto seedBefore=IOSurfaceGetSeed(s);
        if (j==1) IOSurfaceSetValue(s,matrixKey,kCVImageBufferYCbCrMatrix_ITU_R_601_4);
        if (j==2) IOSurfaceSetValue(s,matrixKey,kCVImageBufferYCbCrMatrix_ITU_R_709_2);
        if (j==3) IOSurfaceSetValue(s,matrixKey,kCVImageBufferYCbCrMatrix_SMPTE_240M_1995);
        if (j==4) IOSurfaceSetValue(s,matrixKey,kCVImageBufferYCbCrMatrix_ITU_R_2020);
        CHECK(IOSurfaceGetSeed(s)==seedBefore);
        if (!input || !trace) input=[device newTextureWithDescriptor:d iosurface:s plane:0];
        CHECK(input && input.pixelFormat==pixel && input.iosurface==s && !input.iosurfacePlane);
        if (trace) {
            auto t=(xMetalTexture *)input;
            auto alias=[(xMetalDevice *)device newTextureWithDescriptor:d iosurface:s plane:0];
            CHECK(alias && alias.backing==t.backing && t.bytesPerRow==((width*8+127)&~size_t(127)));
            MTLTextureDescriptor *defaultView=[d copy];
            defaultView.usage=MTLTextureUsageUnknown;
            auto automatic=[(xMetalDevice *)device newTextureWithDescriptor:defaultView iosurface:s plane:0];
            CHECK(automatic && automatic.backing==t.backing && defaultView.usage==MTLTextureUsageUnknown);
            defaultView.pixelFormat=MTLPixelFormatRG8Unorm;
            auto separate=[device newTextureWithDescriptor:defaultView iosurface:s plane:1];
            CHECK(separate && separate.width==width && separate.height==height);
            CHECK(![input newTextureViewWithPixelFormat:MTLPixelFormatRGBA16Float]);
            trace->combined=true;
            trace->format=format;
            trace->matrix=matrix;
            trace->frame=frame;
            trace->width=width;
            trace->height=height;
            trace->gpu[0]=t.backing->gpuAddress();
            trace->pitch[0]=t.bytesPerRow;
            wire->allow(1);
        }
        auto cmd=[queue commandBuffer];
        auto e=[cmd computeCommandEncoder];
        [e setComputePipelineState:pipeline];
        [e setTexture:input atIndex:0];
        [e setSamplerState:point atIndex:0];
        [e setSamplerState:linear atIndex:1];
        [e setBuffer:out offset:0 atIndex:0];
        [e dispatchThreadgroups:MTLSizeMake((width*height+31)/32,1,1)
            threadsPerThreadgroup:MTLSizeMake(32,1,1)];
        [e endEncoding];
        if (j==0 || j==4) produce444(frame);
        const auto seed=IOSurfaceGetSeed(s);
        [cmd commit];
        [cmd waitUntilCompleted];
        if (cmd.error) NSLog(@"%@",cmd.error);
        CHECK(cmd.status==MTLCommandBufferStatusCompleted && IOSurfaceGetSeed(s)==seed);
        if (!trace) {
            auto *p=static_cast<const float *>(out.contents);
            for (size_t y=0;y<height;++y) for (size_t x=0;x<width;++x,p+=8) {
                const auto a=expected444(fullRange,matrix,frame,x,y);
                const auto b=expected444(fullRange,matrix,frame,std::min(x+1,width-1),y);
                const auto c=expected444(fullRange,matrix,frame,x,std::min(y+1,height-1));
                const auto f=expected444(fullRange,matrix,frame,std::min(x+1,width-1),std::min(y+1,height-1));
                for (unsigned k=0;k<4;++k) {
                    CHECK(p[k]==a[k]);
                    const float want=std::floor((9*a[k]+3*b[k]+3*c[k]+f[k])*128.f+0.5f)/2048.f;
                    CHECK(p[4+k]==want);
                }
            }
        }
    }
    if (trace) trace->combined=false;
    CFRelease(s);
}


#if !defined(XMETAL_DRIVER_BUNDLE)
void testConcurrentVideoReopen(xMetalDevice *device, TimelineChannel &wire)
{
    auto surface=make(full,Shape::Compact);
    CHECK(surface);
    auto d=descriptor(0);
    d.pixelFormat=MTLPixelFormat(video420::combinedFormat);
    const auto init=class_getInstanceMethod(xMetalBuffer.class,
        sel_registerName("initWithDevice:buffer:options:"));
    const auto paused=class_getInstanceMethod(xMetalBuffer.class,
        @selector(initVideoPublicationWithDevice:buffer:options:));
    CHECK(init && paused);
    videoBackingBound=dispatch_semaphore_create(0);
    videoBackingResume=dispatch_semaphore_create(0);
    auto readerStarted=dispatch_semaphore_create(0), readerFinished=dispatch_semaphore_create(0);
    const auto allocations=wire.snapshot().allocations;
    method_exchangeImplementations(init,paused);
    pauseVideoBacking=true;
    xMetalTexture *first=nil, *second=nil;
    std::thread writer([&] { @autoreleasepool {
        first=[device newTextureWithDescriptor:d iosurface:surface plane:0];
    } });
    auto wait=[](dispatch_semaphore_t signal) {
        return dispatch_semaphore_wait(signal,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC));
    };
    CHECK(!wait(videoBackingBound));
    // First import has reserved its claim and exited the session lock.
    // Hold its initializer so a racing reopen can observe the old gap.
    std::thread reader([&] { @autoreleasepool {
        dispatch_semaphore_signal(readerStarted);
        second=[device newTextureWithDescriptor:d iosurface:surface plane:0];
        dispatch_semaphore_signal(readerFinished);
    } });
    CHECK(!wait(readerStarted));
    const bool premature=!dispatch_semaphore_wait(readerFinished,dispatch_time(DISPATCH_TIME_NOW,500*NSEC_PER_MSEC));
    dispatch_semaphore_signal(videoBackingResume);
    writer.join();
    reader.join();
    method_exchangeImplementations(init,paused);
    videoBackingBound=videoBackingResume=nil;
    if (premature) fprintf(stderr,"concurrent video reopen retired before backing publication, returned=%d\n",second!=nil);
    CHECK(!premature && first && second && first.backing==second.backing);
    CHECK(wire.snapshot().allocations==allocations+1 && !IOSurfaceGetUseCount(surface));
    CFRelease(surface);
    puts("PASS concurrent 420f readers wait for publication and share one backing");
}
#endif

void testVideoPresentation(xMetalDevice *device, id<MTLLibrary> library, TimelineChannel &wire, unsigned format)
{
    constexpr size_t width = 864, height = 1536, row = 1088;
    auto key = CFSTR("IOSurfaceYCbCrMatrix");
    auto plane = [&](unsigned p) {
        return @{(__bridge id)kIOSurfacePlaneWidth:@(width>>p), (__bridge id)kIOSurfacePlaneHeight:@(height>>p),
                 (__bridge id)kIOSurfacePlaneBytesPerElement:@(1+p), (__bridge id)kIOSurfacePlaneBytesPerRow:@(row),
                 (__bridge id)kIOSurfacePlaneOffset:@(p*row*height), (__bridge id)kIOSurfacePlaneSize:@(row*(height>>p))};
    };
    auto props = @{(__bridge id)kIOSurfaceWidth:@(width), (__bridge id)kIOSurfaceHeight:@(height),
                   (__bridge id)kIOSurfaceBytesPerElement:@1, (__bridge id)kIOSurfaceBytesPerRow:@(row),
                   (__bridge id)kIOSurfaceAllocSize:@(row*(height+height/2)), (__bridge id)kIOSurfacePixelFormat:@(format),
                   (__bridge id)kIOSurfacePlaneInfo:@[plane(0),plane(1)]};
    IOSurfaceRef src = IOSurfaceCreate((__bridge CFDictionaryRef)props);
    CHECK(src && IOSurfaceGetBytesPerRowOfPlane(src,0)==row && IOSurfaceGetBytesPerRowOfPlane(src,1)==row);
    auto color = @{(__bridge id)kIOSurfaceWidth:@(width), (__bridge id)kIOSurfaceHeight:@(height),
                   (__bridge id)kIOSurfaceBytesPerElement:@4, (__bridge id)kIOSurfaceBytesPerRow:@(width*4),
                   (__bridge id)kIOSurfaceAllocSize:@(width*height*4), (__bridge id)kIOSurfacePixelFormat:@(0x42475241u)};
    IOSurfaceRef dst = IOSurfaceCreate((__bridge CFDictionaryRef)color);
    CHECK(dst);
    auto td = [&](MTLPixelFormat pixel, unsigned p = 0) {
        auto d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:pixel width:width>>p height:height>>p mipmapped:NO];
        d.storageMode=MTLStorageModeShared;
        d.usage=MTLTextureUsageUnknown;
        return d;
    };
    auto out = td(MTLPixelFormatBGRA8Unorm);
    out.usage=MTLTextureUsageShaderRead|MTLTextureUsageRenderTarget;
    auto target = [device newTextureWithDescriptor:out iosurface:dst plane:0];
    CHECK(target);
    out.pixelFormat=MTLPixelFormatRGBA32Uint;
    out.usage=MTLTextureUsageShaderWrite;
    CHECK(![device newTextureWithDescriptor:out iosurface:dst plane:0]);
    auto cd=td(MTLPixelFormat(video420::combinedFormat));
    auto yd=td(MTLPixelFormatR8Unorm), uvd=td(MTLPixelFormatRG8Unorm,1);
    xMetalTexture *combined=nil, *luma=nil, *chroma=nil;
    if (format==full) combined=[device newTextureWithDescriptor:cd iosurface:src plane:0];
    luma=[device newTextureWithDescriptor:yd iosurface:src plane:0];
    chroma=[device newTextureWithDescriptor:uvd iosurface:src plane:1];
    if (format==limited) combined=[device newTextureWithDescriptor:cd iosurface:src plane:0];
    CHECK(combined && luma && chroma && !IOSurfaceGetUseCount(src) && cd.usage==MTLTextureUsageUnknown);
    cd.usage=MTLTextureUsageShaderRead;
    auto reopened=[device newTextureWithDescriptor:cd iosurface:src plane:0];
    CHECK(reopened && reopened.backing==combined.backing && reopened.backing!=luma.backing &&
          reopened.backing!=chroma.backing && luma.backing!=chroma.backing);
    CHECK(combined.usage==MTLTextureUsageShaderRead && !combined.buffer && ![device newBufferWithIOSurface:src]);
    CHECK(![device newTextureWithDescriptor:cd iosurface:src plane:1]);
    cd.usage=MTLTextureUsageShaderRead|MTLTextureUsageRenderTarget;
    CHECK(![device newTextureWithDescriptor:cd iosurface:src plane:0]);
    auto draw=[&](NSString *name) {
        auto d=[MTLRenderPipelineDescriptor new];
        d.colorAttachments[0].pixelFormat=MTLPixelFormatBGRA8Unorm;
        auto v=[library newFunctionWithName:@"videoTriangle"], f=[library newFunctionWithName:name];
        NSError *error=nil;
        auto state=[device newRenderPipelineStateWithDescriptor:d vertexFunction:v fragmentFunction:f error:&error];
        if (error) NSLog(@"video render pipeline %@ %@", name, error);
        CHECK(state && !error);
        return state;
    };
    auto rgb=draw(@"videoToBGRA"), yuv=draw(@"videoPlanesToBGRA");
    auto sampler=[device newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
    auto q=[device newCommandQueue];
    auto drawable=[VideoFrameDrawable new];
    drawable.texture=(id)target;
    const auto previous=wire.inspect;
    unsigned frame=0, matrix=0, observations=0;
    bool raw=false;
    wire.inspect=[&](HostChannel &host, const NativeAdrenoAbiSubmitBuffer &ib) {
        xMetalTexture *inputs[2]={raw ? luma : combined,chroma};
        uint64_t targetAddr=target.backing->gpuAddress();
        bool sawTarget=false, sawTextures=false;
        auto inspect=[&](auto &&self, uint64_t address, size_t nwords, unsigned depth) -> void {
            CHECK(depth<3);
            const auto *words=reinterpret_cast<const uint32_t *>(host.translate(address,4*nwords,1));
            for (size_t i=0;i<nwords;) {
                const auto hdr=words[i++], type=hdr>>28, n=hdr&(type==4 ? 127u : 16383u);
                CHECK((type==4 || type==7) && n<=nwords-i);
                if (type==4) {
                    const auto reg=(hdr>>8)&0x3ffff;
                    for (unsigned j=0;j+1<n;++j)
                        sawTarget |= (words[i+j]|(uint64_t(words[i+j+1])<<32))==targetAddr;
                    if (reg==0xa9e4 && n>=2) {
                        auto table=words[i]|(uint64_t(words[i+1])<<32);
                        if (table) {
                            auto *desc=reinterpret_cast<const uint32_t *>(host.translate(table,raw ? 128 : 64,1));
                            for (unsigned p=0;p<(raw ? 2u : 1u);++p,desc+=16) {
                                CHECK((desc[0]|(uint64_t(desc[1]&0x1ffffu)<<32))==inputs[p].backing->gpuAddress());
                                CHECK(desc[2]==((width>>p)|((height>>p)<<15)));
                                CHECK((desc[6]&0xffffff)==inputs[p].bytesPerRow*8);
                            }
                            sawTextures=true;
                        }
                    }
                } else if (((hdr>>16)&127u)==0x3f) {
                    CHECK(n==3);
                    self(self,words[i]|(uint64_t(words[i+1])<<32),words[i+2],depth+1);
                }
                i+=n;
            }
        };
        inspect(inspect,ib.iova,ib.bytes/4,0);
        CHECK(sawTarget && sawTextures);
        for (unsigned p=0;p<(raw ? 2u : 1u);++p) {
            const auto pitch=inputs[p].bytesPerRow;
            const auto rows=height>>p;
            const auto *data=host.translate(inputs[p].backing->gpuAddress(),pitch*rows,1);
            for (auto y : {size_t(0), rows/2, rows-1}) {
                if (raw) {
                    for (size_t x=0;x<row;++x) CHECK(data[y*pitch+x]==(x<width ? value(frame,p,x,y) : 0));
                } else {
                    const auto *samples=reinterpret_cast<const _Float16 *>(data+y*pitch);
                    for (size_t x=0;x<width;++x) {
                        const auto want=expected(format,matrix,frame,x,y,width,height);
                        for (unsigned c=0;c<4;++c) {
                            const float actual=samples[4*x+c];
                            if (actual!=want[c])
                                fprintf(stderr,"NV12 %x submission=%u frame=%u matrix=%u x=%zu y=%zu c=%u got=%f expected=%f\n",
                                        format,observations,frame,matrix,x,y,c,actual,want[c]);
                            CHECK(actual==want[c]);
                        }
                    }
                }
            }
        }
        ++observations;
    };
    auto fill=[&](unsigned next, bool seeded) {
        const auto seed=IOSurfaceGetSeed(src);
        if (seeded) CHECK(!IOSurfaceLock(src,0,nullptr));
        for (unsigned p=0;p<2;++p) {
            auto *bytes=static_cast<uint8_t *>(IOSurfaceGetBaseAddressOfPlane(src,p));
            for (size_t y=0;y<(height>>p);++y) {
                for (size_t x=0;x<width;++x) bytes[y*row+x]=value(next,p,x,y);
                std::memset(bytes+y*row+width,0xee,row-width);
            }
        }
        if (seeded) CHECK(!IOSurfaceUnlock(src,0,nullptr));
        CHECK((IOSurfaceGetSeed(src)!=seed)==seeded);
        frame=next;
    };
    auto submit=[&](bool accept) {
        auto cmd=[q commandBuffer];
        auto pass=[xMetalRenderPassDescriptor new];
        pass.colorTexture=target;
        pass.loadAction=MTLLoadActionClear;
        pass.storeAction=MTLStoreActionStore;
        auto encoder=[cmd renderCommandEncoderWithDescriptor:pass];
        CHECK(encoder);
        [encoder setRenderPipelineState:raw ? yuv : rgb];
        [encoder setFragmentTexture:raw ? luma : combined atIndex:0];
        if (raw) [encoder setFragmentTexture:chroma atIndex:1];
        [encoder setFragmentSamplerState:sampler atIndex:0];
        [encoder drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [encoder endEncoding];
        [cmd presentDrawable:drawable];
        const auto before=wire.snapshot().submissions;
        const auto forwards=drawable.forwards;
        if (accept) wire.allow(1);
        [cmd commit];
        [cmd waitUntilCompleted];
        if (accept && cmd.error) NSLog(@"video render %@",cmd.error);
        CHECK(cmd.status==(accept ? MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError));
        CHECK(wire.snapshot().submissions==before+unsigned(accept) && drawable.forwards==forwards+unsigned(accept));
        CHECK(!IOSurfaceGetUseCount(src));
    };
    fill(1,true);
    submit(true);
    submit(true);
    // The synthetic producer finishes writing mapped bytes before command
    // commit without publishing a CPU write lock or updating the seed.
    fill(2,false);
    submit(true);
    IOSurfaceSetValue(src,key,kCVImageBufferYCbCrMatrix_SMPTE_240M_1995);
    submit(false);
    IOSurfaceSetValue(src,key,kCVImageBufferYCbCrMatrix_ITU_R_709_2);
    matrix=1;
    submit(true);
    fill(3,true);
    submit(true);
    raw=true;
    submit(true);
    fill(4,true);
    submit(true);
    CHECK(observations==7);
    wire.inspect=previous;
    CFRelease(dst);
    CFRelease(src);
    printf("PASS %s 864x1536 row=1088 raw/combined BGRA draws, presentation forwarding and stale-frame recovery\n",
           format==full ? "420f" : "420v");
}
}

int main(int argc,char **argv)
{
    @autoreleasepool {
        CHECK(argc==3);
        bool apple=!std::strcmp(argv[2],"apple"),baseline=!std::strcmp(argv[2],"base");
        if (!apple && !baseline) {
            testVideoRows(360,784,448,3072,1);
            testVideoRows(720,1522,768,5888,2);
            testVideoRows(1272,2772,1280,10240,4);
            puts("PASS staged 420 rows at 1/2/4 stripes, 6 matrices/ranges, edge taps and padding");
        }
        Trace trace;
        std::shared_ptr<Session> session;
        TimelineChannel *wire=nullptr;
        id<MTLDevice> device=nil;
        if (apple) device=MTLCreateSystemDefaultDevice();
        else {
            auto channel=std::make_unique<TimelineChannel>();
            wire=channel.get();
            wire->host.device.va_size=64u<<20;
            wire->host.params.max_bo_bytes=16u<<20;
            wire->inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
                trace.inspect(host,ib.iova,ib.bytes/4);
            };
            CHECK(!Session::open(std::move(channel),session));
            device=(id)[[xMetalDevice alloc] initWithSession:session];
        }
        CHECK(device);
        if (baseline) {
            auto s=make(full,Shape::Compact);
            CHECK(s && ![device newTextureWithDescriptor:descriptor(0) iosurface:s plane:0] &&
                       ![device newTextureWithDescriptor:descriptor(1) iosurface:s plane:1]);
            CHECK(!IOSurfaceGetUseCount(s));
            CFRelease(s);
            puts("PASS baseline 360x784 420f R8 + RG8 refused");
            return 0;
        }
        NSError *error=nil;
        auto lib=[device newLibraryWithURL:[NSURL fileURLWithPath:@(argv[1])] error:&error];
        if (error) NSLog(@"library %@",error);
        CHECK(lib && !error);
        if (!apple) {
            auto d=(xMetalDevice *)device;
#if !defined(XMETAL_DRIVER_BUNDLE)
            @autoreleasepool { testConcurrentVideoReopen(d,*wire); }
#endif
            for (auto format : {full,limited}) @autoreleasepool { testVideoPresentation(d,lib,*wire,format); }
        }
        auto fn=[lib newFunctionWithName:@"planePair"];
        auto pipeline=[device newComputePipelineStateWithFunction:fn error:&error];
        if (error) NSLog(@"%@",error);
        CHECK(lib && fn && pipeline && !error);
        auto triplet = [device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"planeTriplet"] error:&error];
        CHECK(triplet && !error);
        testVideoCache(device,!apple);
        testPlanarPool(device,wire,triplet,pipeline);
        testPlanarPool(device,wire,triplet,pipeline,true);
        auto coreVideo = make(planar8,Shape::CoreVideo,720,1280);
        testPlanar8(device,wire,coreVideo);
        CFRelease(coreVideo);
        if (!apple) {
            auto padded = makePaddedPlanar8();
            CHECK(padded && IOSurfaceGetBytesPerRow(padded)==1184 && IOSurfaceGetAllocSize(padded)==1515584);
            testPlanar8(device,wire,padded);
            CFRelease(padded);
            if (auto overlapping = makePaddedPlanar8(true)) {
                auto d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
                                              width:360 height:640 mipmapped:NO];
                d.storageMode = MTLStorageModeShared;
                d.usage = MTLTextureUsageUnknown;
                CHECK(![device newTextureWithDescriptor:d iosurface:overlapping plane:2]);
                CHECK(!IOSurfaceGetUseCount(overlapping));
                CFRelease(overlapping);
            }
        }
        for (auto format : {kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,kCVPixelFormatType_420YpCbCr10BiPlanarFullRange})
            testP010Planes(device,wire,format);
        puts("PASS x420/xf20 raw R16/RG16 planes, refresh, padding and transformed view isolation");
        testOddVideo(device,60);
        testOddVideo(device,61);
        puts("PASS odd 420f chroma extent, edge pixels, import and row padding");
        auto combined=[device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"combined420"] error:&error];
        CHECK(combined && !error);
        if (!apple) for (auto shape : {Shape::Overlap,Shape::BadElement,Shape::BadDimensions}) {
            auto s=make(full,shape);
            if (!s) continue;
            for (unsigned p=0;p<2;++p) CHECK(![device newTextureWithDescriptor:descriptor(p) iosurface:s plane:p]);
            auto d=descriptor(0);
            d.pixelFormat=MTLPixelFormat(500);
            CHECK(![device newTextureWithDescriptor:d iosurface:s plane:0]);
            CHECK(!IOSurfaceGetUseCount(s));
            CFRelease(s);
        }
        for (unsigned format : {full,limited}) for (auto shape : {Shape::Compact,Shape::Padded,Shape::CoreVideo}) {
            IOSurfaceRef s=make(format,shape);
            CHECK(s);
            if (shape==Shape::Compact) CHECK(IOSurfaceGetBytesPerRow(s)==384 && IOSurfaceGetAllocSize(s)==432768 &&
                                              IOSurfaceGetBytesPerRowOfPlane(s,0)==368);
            @autoreleasepool {
                if (!apple) negative((xMetalDevice *)device,s);
                testPair(device,pipeline,s,apple ? nullptr : &trace,wire);
            }
            if (!apple) CHECK(!IOSurfaceGetUseCount(s));
            @autoreleasepool { testCombined(device,combined,s,apple ? nullptr : &trace,wire); }
            if (!apple) CHECK(!IOSurfaceGetUseCount(s));
            CFRelease(s);
        }
        CHECK(apple || (trace.launches==12 && trace.converted==30));
        auto combined444=[device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"combined444"] error:&error];
        CHECK(combined444 && !error);
        if (!apple) for (bool badSubsampling : {true,false}) {
            auto surface=makeVideo444(kCVPixelFormatType_444YpCbCr8BiPlanarFullRange,badSubsampling,!badSubsampling);
            auto d=descriptor(0);
            d.width=d.height=352;
            d.pixelFormat=MTLPixelFormat(503);
            CHECK(surface && ![device newTextureWithDescriptor:d iosurface:surface plane:0]);
            CFRelease(surface);
        }
        for (unsigned format : {kCVPixelFormatType_444YpCbCr8BiPlanarFullRange,
                                kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange}) {
            for (bool compact : {true,false}) @autoreleasepool {
                testVideo444(device,combined444,apple ? nullptr : &trace,wire,format,compact);
            }
        }
        CHECK(apple || trace.converted==50);
        puts(apple ? "PASS Apple GPU 444f/v 20 dispatches, nearest/linear colors and matrices" :
                     "PASS A840 444f/v 20 dispatches, full-resolution plane bounds, alias, matrix and seed updates");
        puts(apple ? "PASS Apple GPU 30 YCBCR8_420_2P dispatches of 256 samples" :
             "PASS A840 combined 420f/420v 30 dispatches, row padding, matrix and seed updates, alias checks");
        puts(apple ? "PASS Apple GPU 420f/420v 12 paired sampler results" :
                     "PASS xMetal 420f/420v 12 A840 dispatches, plane rows, late updates, aliases, rejection and retirement");
    }
}
