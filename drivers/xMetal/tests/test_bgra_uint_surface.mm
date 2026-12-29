// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalIOSurface.h"
#import "../xMetalLibrary.h"
#import "../RecordedWork.hpp"
#import "../System/LibraryFiles.h"
#include "system_surface_fixture.hpp"
#include "TimelineChannel.hpp"
#include "IB2Oracle.hpp"
#include <map>
#include <vector>

using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

namespace {
constexpr size_t carrierWidth = 864, fullWidth = 216, height = 1536, row = 3456;
constexpr size_t bytes = row * height + 64, gpuRow = 3584;
constexpr uint32_t bgra = 0x42475241;
constexpr uint32_t value[]{0x10203040,0x50607080,0x90a0b0c0,0xd0e0f0ff};

IOSurfaceRef carrier(uint32_t cache, bool casting = true, bool validComponents = true)
{
    return IOSurfaceCreate((__bridge CFDictionaryRef)@{
        (__bridge NSString *)kIOSurfaceWidth:@(carrierWidth),
        (__bridge NSString *)kIOSurfaceHeight:@(height),
        (__bridge NSString *)kIOSurfaceBytesPerElement:@4,
        (__bridge NSString *)kIOSurfaceBytesPerRow:@(row),
        (__bridge NSString *)kIOSurfaceAllocSize:@(bytes),
        (__bridge NSString *)kIOSurfacePixelFormat:@(bgra),
        (__bridge NSString *)kIOSurfaceCacheMode:@(cache),
        (__bridge NSString *)kIOSurfacePixelSizeCastingAllowed:@(casting),
        (__bridge NSString *)kIOSurfaceSubsampling:@(kIOSurfaceSubsamplingNone),
        (__bridge NSString *)kIOSurfacePlaneComponentBitDepths:@[@8,@8,@8,@8],
        (__bridge NSString *)kIOSurfacePlaneComponentBitOffsets:@[@0,@8,@16,@24],
        (__bridge NSString *)kIOSurfacePlaneComponentNames:@[@(validComponents ? kIOSurfaceComponentNameBlue :
            kIOSurfaceComponentNameRed),@(kIOSurfaceComponentNameGreen),@(kIOSurfaceComponentNameRed),
            @(kIOSurfaceComponentNameAlpha)],
        (__bridge NSString *)kIOSurfacePlaneComponentTypes:@[@1,@1,@1,@1],
        (__bridge NSString *)kIOSurfacePlaneComponentRanges:@[@1,@1,@1,@1],
    });
}

void checkPixels(IOSurfaceRef surface, const std::vector<uint8_t> &expected)
{
    CHECK(!IOSurfaceLock(surface,kIOSurfaceLockReadOnly,nullptr));
    CHECK(!std::memcmp(IOSurfaceGetBaseAddress(surface),expected.data(),expected.size()));
    CHECK(!IOSurfaceUnlock(surface,kIOSurfaceLockReadOnly,nullptr));
}

void exercise(IOSurfaceRef surface, NSString *libraryPath, size_t width)
{
    CHECK(surface && IOSurfaceGetWidth(surface) == carrierWidth && IOSurfaceGetHeight(surface) == height &&
          IOSurfaceGetBytesPerRow(surface) == row && IOSurfaceGetAllocSize(surface) == bytes &&
          IOSurfaceGetBytesPerElement(surface) == 4 && !IOSurfaceGetPlaneCount(surface));
    const size_t visible = width * sizeof(value);
    const size_t last = (height - 1) * row + visible - sizeof(value);
    std::vector<uint8_t> expected(bytes,0x83), uploaded;
    for (size_t y = 0; y < height; ++y) {
        std::memset(expected.data()+y*row,0x61,visible);
        std::memset(expected.data()+y*row+visible,0x72,row-visible);
    }
    CHECK(!IOSurfaceLock(surface,0,nullptr));
    std::memcpy(IOSurfaceGetBaseAddress(surface),expected.data(),bytes);
    CHECK(!IOSurfaceUnlock(surface,0,nullptr));

    Events closed;
    unsigned launches = 0;
    uint64_t target = 0;
    @autoreleasepool {
        auto channel = std::make_unique<TimelineChannel>();
        auto *wire = channel.get();
        closed = wire->snapshot();
        wire->host.params.max_bo_bytes = 8 << 20;
        wire->host.device.va_size = 32 << 20;
        wire->inspect = [&](HostChannel &host, const NativeAdrenoAbiSubmitBuffer &ib) {
            CHECK(host.program(ib,0xa9b3).bytes);
            std::map<unsigned,uint32_t> regs;
            const auto *p = reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
            CHECK(ib2_test::walk(p,ib.bytes/4,[&](size_t,bool reg,unsigned key,const uint32_t *v,unsigned n) {
                if (reg) for (unsigned i = 0; i < n; ++i) regs[key+i] = v[i];
                if (reg || key != 0x33) return true;
                CHECK(n == 4 && v[1] == 1 && v[2] == 1 && v[3] == 1);
                const auto table = regs.at(0xa9f8) | uint64_t(regs.at(0xa9f9)) << 32;
                const auto *d = reinterpret_cast<const uint32_t *>(host.translate(table,64,1));
                CHECK(d && (d[0] | uint64_t(d[1] & 0x1ffffu) << 32) == target);
                CHECK(d[2] == (width | (height << 15)) && (d[3] & 255u) == 131u); // FMT6_32_32_32_32_UINT
                CHECK((d[6] & 0xffffffu) == gpuRow * 8 && d[7] == gpuRow * height / 4096);
                auto *pixels = static_cast<uint8_t *>(host.translate(target,gpuRow*height,3));
                CHECK(pixels);
                for (size_t y = 0; y < height; ++y) {
                    CHECK(!std::memcmp(pixels+y*gpuRow,uploaded.data()+y*row,visible));
                    // Distinguish the staging suffix from the host suffix.
                    // Publication must leave every skipped host byte alone.
                    std::memset(pixels+y*gpuRow+visible,0xa5,gpuRow-visible);
                }
                // Emulate the isolated GPU store at fence retirement. This
                // verifies staged publication independently of shader execution.
                std::memcpy(pixels + (height-1)*gpuRow + (width-1)*16,value,sizeof(value));
                ++launches;
                return true;
            }));
        };

        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto device = [[xMetalDevice alloc] initWithSession:session];
        auto d = targetDescriptor(width,height);
        d.pixelFormat = MTLPixelFormatRGBA32Uint;
        d.usage = MTLTextureUsageShaderWrite;
        for (size_t badWidth : {size_t(0),fullWidth-2,fullWidth+1,carrierWidth}) {
            MTLTextureDescriptor *bad = [d copy];
            bad.width = badWidth;
            CHECK(![device newTextureWithDescriptor:bad iosurface:surface plane:0]);
        }
        MTLTextureDescriptor *bad = [d copy];
        bad.height++;
        CHECK(![device newTextureWithDescriptor:bad iosurface:surface plane:0]);
        bad = [d copy];
        bad.usage |= MTLTextureUsageShaderRead;
        CHECK(![device newTextureWithDescriptor:bad iosurface:surface plane:0]);
        bad = [d copy];
        bad.hazardTrackingMode = MTLHazardTrackingModeUntracked;
        CHECK(![device newTextureWithDescriptor:bad iosurface:surface plane:0]);
        CHECK(![device newTextureWithDescriptor:d iosurface:surface plane:1]);
        auto wrongTag = makeImage(carrierWidth,height,row,bytes,0,0x52474241);
        CHECK(wrongTag && ![device newTextureWithDescriptor:d iosurface:wrongTag plane:0]);
        CHECK(!IOSurfaceGetUseCount(wrongTag));
        CFRelease(wrongTag);
        for (bool casting : {false,true}) {
            auto invalid = carrier(kIOMapCopybackCache,casting,!casting);
            CHECK(invalid && ![device newTextureWithDescriptor:d iosurface:invalid plane:0] &&
                  !IOSurfaceGetUseCount(invalid));
            CFRelease(invalid);
        }
        CHECK(!device.currentAllocatedSize && !IOSurfaceGetUseCount(surface));
        CHECK(![device newTextureWithDescriptor:d]);

        // A component-free default-cache carrier can independently back
        // BGRA8 sampling. The same request must not borrow a live uint4 BO,
        // even if both descriptors have identical dimensions.
        if (IOSurfaceGetCacheMode(surface) == kIOSurfaceMapDefaultCache) {
            auto plain = makeImage(carrierWidth,height,row,row*height);
            auto sample = targetDescriptor(width,height);
            sample.usage = MTLTextureUsageShaderRead;
            CHECK(plain);
            @autoreleasepool {
                auto writer = [device newTextureWithDescriptor:d iosurface:plain plane:0];
                CHECK(writer && ![device newTextureWithDescriptor:sample iosurface:plain plane:0]);
                CHECK(writer.iosurface == plain && IOSurfaceGetUseCount(plain) == 1);
            }
            @autoreleasepool {
                CHECK(!IOSurfaceGetUseCount(plain));
                CHECK([device newTextureWithDescriptor:sample iosurface:plain plane:0]);
            }
            CHECK(!IOSurfaceGetUseCount(plain));
            CFRelease(plain);
        }

        @autoreleasepool {
            auto t = [device newTextureWithDescriptor:d iosurface:surface plane:0];
            CHECK(t && t.width == width && t.height == height && t.pixelFormat == d.pixelFormat &&
                  t.usage == d.usage && t.storageMode == MTLStorageModeShared && t.iosurface == surface &&
                  t.bytesPerRow == gpuRow && IOSurfaceGetUseCount(surface) == 1);
            CHECK(![device newTextureWithDescriptor:d iosurface:surface plane:0]);
            target = t.backing->gpuAddress();
            uint32_t readback[4]{};
            [t getBytes:readback bytesPerRow:16 fromRegion:MTLRegionMake2D(width-1,height-1,1,1) mipmapLevel:0];
            for (const auto v : readback) CHECK(v == 0x61616161u);
            NSError *error = nil;
            auto lib = [device newLibraryWithFile:libraryPath error:&error];
            if (error) NSLog(@"%@",error);
            CHECK(lib && !error);
            auto pso = [device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"writeRawBGRA"] error:&error];
            if (error) NSLog(@"%@",error);
            CHECK(pso && !error);
            auto queue = [device newCommandQueue];
            enum class ProducerUpdate { None, Raw, Locked };
            auto submit = [&](ProducerUpdate producerUpdate) {
                uploaded = expected;
                const auto before = launches;
                auto cmd = [queue commandBuffer];
                auto enc = [cmd computeCommandEncoder];
                [enc setComputePipelineState:pso];
                [enc setTexture:t atIndex:3];
                [enc dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
                [enc endEncoding];
                const auto seed = IOSurfaceGetSeed(surface);
                [cmd commit];
                if (producerUpdate != ProducerUpdate::None) {
                    // The upload is complete and the GPU fence is held.
                    wire->await(before+1,before+1);
                    const bool locked = producerUpdate == ProducerUpdate::Locked;
                    if (locked) CHECK(!IOSurfaceLock(surface,0,nullptr));
                    auto *base = static_cast<uint8_t *>(IOSurfaceGetBaseAddress(surface));
                    base[0] = expected[0] = locked ? 0x94 : 0x95;
                    base[last+sizeof(value)] = expected[last+sizeof(value)] = 0x96;
                    if (locked) CHECK(!IOSurfaceUnlock(surface,0,nullptr));
                    CHECK(IOSurfaceGetSeed(surface) == seed+unsigned(locked));
                }
                wire->allow(1);
                [cmd waitUntilCompleted];
                if (producerUpdate != ProducerUpdate::None) {
                    CHECK(cmd.status == MTLCommandBufferStatusError && cmd.error);
                } else {
                    if (cmd.error) NSLog(@"%@",cmd.error);
                    CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error);
                    std::memcpy(expected.data()+last,value,sizeof(value));
                }
                CHECK(launches == before+1 && wire->snapshot().submissions == before+1 &&
                      IOSurfaceGetSeed(surface) == seed+1);
                checkPixels(surface,expected);
            };
            submit(ProducerUpdate::None);
            [t getBytes:readback bytesPerRow:16 fromRegion:MTLRegionMake2D(width-1,height-1,1,1) mipmapLevel:0];
            CHECK(!std::memcmp(readback,value,sizeof(value)));
            if (width < fullWidth) {
                // Model a peer GPU write that completed between submissions
                // without an IOSurface CPU write lock to update the seed.
                const auto seed = IOSurfaceGetSeed(surface);
                *static_cast<uint8_t *>(IOSurfaceGetBaseAddress(surface)) = expected[0] = 0x91;
                CHECK(IOSurfaceGetSeed(surface) == seed);
                submit(ProducerUpdate::None);
                submit(ProducerUpdate::Raw);
                submit(ProducerUpdate::Locked);
                // A later synchronized command can publish normally.
                submit(ProducerUpdate::None);
            }
        }
        CHECK(!session->close() && !IOSurfaceGetUseCount(surface));
    }
    CHECK(closed.waitForClose());
    std::printf("PASS BGRA uint4 cache=%x width=%zu FMT6_UINT 131, staged %zu->%zu, carrier exact after fence%s\n",
                IOSurfaceGetCacheMode(surface),width,row,gpuRow,width<fullWidth ? ", peer updates checked" : "");
}
}

int main(int argc,char **argv)
{
    @autoreleasepool {
        CHECK(argc == 2);
        for (uint32_t cache : {uint32_t(kIOSurfaceMapDefaultCache),uint32_t(kIOMapCopybackCache)})
            for (size_t width : {fullWidth,fullWidth-1}) {
                auto surface = carrier(cache);
                CHECK(surface && IOSurfaceGetCacheMode(surface) == cache &&
                      IOSurfaceGetNumberOfComponentsOfPlane(surface,0) == 4);
                exercise(surface,@(argv[1]),width);
                CFRelease(surface);
            }
    }
}
