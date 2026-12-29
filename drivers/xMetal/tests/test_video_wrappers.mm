// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "xMetalIOSurface.h"
#import "xMetalLibrary.h"
#import "RecordedWork.hpp"
#import <CoreVideo/CoreVideo.h>
#include "TimelineChannel.hpp"
#include "System/Video420.hpp"

using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalDevice (VideoWrapperTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

static CVPixelBufferRef make(OSType format)
{
    CVPixelBufferRef cv=nullptr;
    auto props=@{(__bridge NSString *)kCVPixelBufferIOSurfacePropertiesKey:@{}};
    CHECK(!CVPixelBufferCreate(nullptr,352,352,format,(__bridge CFDictionaryRef)props,&cv));
    return cv;
}

static IOSurfaceRef lookup(IOSurfaceRef first)
{
    const auto port=IOSurfaceCreateMachPort(first);
    CHECK(port!=MACH_PORT_NULL);
    const auto second=IOSurfaceLookupFromMachPort(port);
    CHECK(!mach_port_deallocate(mach_task_self(),port));
    CHECK(second && second!=first && IOSurfaceGetID(first)==IOSurfaceGetID(second));
    CHECK(IOSurfaceGetBaseAddress(first)==IOSurfaceGetBaseAddress(second));
    return second;
}

static MTLTextureDescriptor *descriptor(IOSurfaceRef s, unsigned pixel, unsigned plane=0)
{
    auto d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormat(pixel)
        width:IOSurfaceGetWidthOfPlane(s,plane) height:IOSurfaceGetHeightOfPlane(s,plane) mipmapped:NO];
    d.storageMode=MTLStorageModeShared;
    d.usage=MTLTextureUsageShaderRead;
    return d;
}

static void produce(IOSurfaceRef s,uint8_t y)
{
    CHECK(!IOSurfaceLock(s,0,nullptr));
    auto *luma=static_cast<uint8_t *>(IOSurfaceGetBaseAddressOfPlane(s,0));
    auto *uv=static_cast<uint8_t *>(IOSurfaceGetBaseAddressOfPlane(s,1));
    for (size_t j=0;j<IOSurfaceGetHeightOfPlane(s,0);++j)
        std::memset(luma+j*IOSurfaceGetBytesPerRowOfPlane(s,0),y,IOSurfaceGetWidthOfPlane(s,0));
    for (size_t j=0;j<IOSurfaceGetHeightOfPlane(s,1);++j)
        for (size_t i=0;i<IOSurfaceGetWidthOfPlane(s,1);++i) {
            uv[j*IOSurfaceGetBytesPerRowOfPlane(s,1)+2*i]=95;
            uv[j*IOSurfaceGetBytesPerRowOfPlane(s,1)+2*i+1]=169;
        }
    CHECK(!IOSurfaceUnlock(s,0,nullptr));
}

static void sample(id<MTLDevice> device,id<MTLLibrary> lib,TimelineChannel *wire,
                   xMetalTexture *input,bool full,bool chroma444,video420::Matrix matrix,uint8_t y)
{
    NSError *error=nil;
    auto pipeline=[device newComputePipelineStateWithFunction:
        [lib newFunctionWithName:chroma444 ? @"combined444" : @"combined420"] error:&error];
    if (error) NSLog(@"%@",error);
    CHECK(pipeline);
    auto sd=[MTLSamplerDescriptor new];
    auto sampler=[device newSamplerStateWithDescriptor:sd];
    auto queue=[device newCommandQueue];
    auto out=[device newBufferWithLength:1024 options:MTLResourceStorageModeShared];
    CHECK(sampler && queue && out);
    auto cmd=[queue commandBuffer];
    auto enc=[cmd computeCommandEncoder];
    [enc setComputePipelineState:pipeline];
    [enc setTexture:(id<MTLTexture>)input atIndex:0];
    [enc setSamplerState:sampler atIndex:0];
    if (chroma444) [enc setSamplerState:sampler atIndex:1];
    [enc setBuffer:out offset:0 atIndex:0];
    [enc dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
    [enc endEncoding];
    unsigned inspected=0;
    wire->inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &) {
        auto ptr=host.translate(input.backing->gpuAddress(),input.bytesPerRow*input.height,1);
        CHECK(ptr);
        uint16_t want[4]{};
        video420::emitPixel(video420::transform(full,matrix),y,4*(95-128),4*(169-128),want);
        CHECK(!std::memcmp(want,ptr,sizeof(want)));
        ++inspected;
    };
    wire->allow(1);
    [cmd commit];
    [cmd waitUntilCompleted];
    if (cmd.error) NSLog(@"%@",cmd.error);
    CHECK(cmd.status==MTLCommandBufferStatusCompleted && inspected==1);
    wire->inspect=nullptr;
}

int main(int argc,char **argv)
{
    @autoreleasepool {
        CHECK(argc==2);
        auto channel=std::make_unique<TimelineChannel>();
        auto wire=channel.get();
        wire->host.device.va_size=64u<<20;
        wire->host.params.max_bo_bytes=16u<<20;
        std::shared_ptr<Session> s, otherSession;
        CHECK(!Session::open(std::move(channel),s));
        CHECK(!Session::open(std::make_unique<TimelineChannel>(),otherSession));
        auto dev=[[xMetalDevice alloc] initWithSession:s];
        auto other=[[xMetalDevice alloc] initWithSession:otherSession];
        CHECK(dev && other);
        auto metalDevice=(id<MTLDevice>)dev;
        NSError *error=nil;
        auto lib=[metalDevice newLibraryWithURL:[NSURL fileURLWithPath:@(argv[1])] error:&error];
        if (error) NSLog(@"%@",error);
        CHECK(lib);
        for (auto format:{kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                         kCVPixelFormatType_444YpCbCr8BiPlanarFullRange,kCVPixelFormatType_444YpCbCr8BiPlanarVideoRange}) {
            const bool chroma444=(format>>8)==0x343434;
            const bool full=(format&255)=='f';
            auto cv=make(format);
            auto first=CVPixelBufferGetIOSurface(cv);
            auto second=lookup(first);
            @autoreleasepool {
                auto d=descriptor(first,chroma444 ? 503 : 500);
                auto rgba=[dev newTextureWithDescriptor:d iosurface:first plane:0];
                CHECK(rgba);
                auto alias=[dev newTextureWithDescriptor:d iosurface:second plane:0];
                {
                    CHECK(alias && alias.backing==rgba.backing);
                    CHECK(alias.iosurface && IOSurfaceGetID(alias.iosurface)==IOSurfaceGetID(second));
                }
                CHECK(![other newTextureWithDescriptor:d iosurface:second plane:0]);
                auto uvDesc=descriptor(second,MTLPixelFormatRG8Unorm,1);
                auto uv=[dev newTextureWithDescriptor:uvDesc iosurface:second plane:1];
                CHECK(uv && uv.backing!=rgba.backing && uv.iosurface==second);
                auto yDesc=descriptor(first,MTLPixelFormatR8Unorm);
                auto yTex=[dev newTextureWithDescriptor:yDesc iosurface:first plane:0];
                CHECK(yTex);
                {
                    auto aliasY=[dev newTextureWithDescriptor:yDesc iosurface:second plane:0];
                    CHECK(aliasY && aliasY.backing==yTex.backing && aliasY.backing!=uv.backing);
                    CHECK(![other newTextureWithDescriptor:uvDesc iosurface:second plane:1]);
                    --d.width;
                    CHECK(![dev newTextureWithDescriptor:d iosurface:second plane:0]);
                    ++d.width;
                    d.usage|=MTLTextureUsageRenderTarget;
                    CHECK(![dev newTextureWithDescriptor:d iosurface:second plane:0]);
                    d.usage=MTLTextureUsageShaderRead;
                    CHECK(![dev newBufferWithIOSurface:second]);
                    if (!chroma444) {
                        auto rw=descriptor(second,540);
                        rw.usage=MTLTextureUsageRenderTarget;
                        CHECK(![dev newTextureWithDescriptor:rw iosurface:second plane:0]);
                    }
                    produce(second,96);
                    sample(metalDevice,lib,wire,alias,full,chroma444,video420::Matrix::BT601,96);
                    const auto seed=IOSurfaceGetSeed(second);
                    IOSurfaceSetValue(second,CFSTR("IOSurfaceYCbCrMatrix"),CFSTR("ITU_R_709_2"));
                    CHECK(IOSurfaceGetSeed(first)==seed);
                    sample(metalDevice,lib,wire,rgba,full,chroma444,video420::Matrix::BT709,96);
                    produce(first,120);
                    CHECK(IOSurfaceGetSeed(second)!=seed);
                    sample(metalDevice,lib,wire,alias,full,chroma444,video420::Matrix::BT709,120);
                    uint8_t result=0;
                    [aliasY getBytes:&result bytesPerRow:1 fromRegion:MTLRegionMake2D(0,0,1,1) mipmapLevel:0];
                    CHECK(result==120);
                    if (!chroma444) {
                        IOSurfaceSetValue(second,CFSTR("IOSurfaceChromaLocationTopField"),CFSTR("Left"));
                        CHECK(![dev newTextureWithDescriptor:d iosurface:second plane:0]);
                    }
                }
            }
            if (!chroma444) @autoreleasepool {
                IOSurfaceRemoveValue(second,CFSTR("IOSurfaceChromaLocationTopField"));
                auto rw=descriptor(first,540);
                rw.usage=MTLTextureUsageRenderTarget;
                auto writer=[dev newTextureWithDescriptor:rw iosurface:first plane:0];
                CHECK(writer);
                CHECK(![dev newTextureWithDescriptor:descriptor(second,500) iosurface:second plane:0]);
                CHECK(![dev newTextureWithDescriptor:descriptor(second,MTLPixelFormatRG8Unorm,1) iosurface:second plane:1]);
            }
            std::printf("PASS FourCC=%08x %s\n",format,
                       "aliases, distinct views, producer seed, matrix updates, exclusions");
            CFRelease(second);
            CFRelease(cv);
        }
    }
}
