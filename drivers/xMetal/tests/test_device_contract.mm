// SPDX-License-Identifier: BSD-2-Clause-Patent
// This exercises the public descriptors and queue lifetime. The host transport
// supplies no Metal device and the test never submits a GPU command.
#import "../xMetal.h"
#import "HostChannel.hpp"
#import "../System/DeviceContract.hpp"
#if defined(XMETAL_FDL)
#import "../System/DeviceProfile.hpp"
#include "xMetalRateMap.hpp"
#include "SparseRegions.hpp"
#endif
#include <atomic>
#include <cstring>
#include <thread>

using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
- (NSUInteger)featureProfile;
- (BOOL)deviceOrFeatureProfileSupportsFeatureSet:(NSUInteger)set;
- (BOOL)isFramebufferReadSupported;
- (BOOL)supportsProgrammableBlending;
- (BOOL)supportsArgumentBuffers;
- (BOOL)supportsArgumentBuffersTier2;
- (BOOL)supportsMemorylessRenderTargets;
- (BOOL)supportsBufferlessClientStorageTexture;
- (BOOL)supportsExtendedXR10Formats;
- (BOOL)supportsYCBCRFormats;
- (BOOL)supportsTileShaders;
- (BOOL)supportsImageBlocks;
- (BOOL)supportsMeshShaders;
- (BOOL)supportsBinaryArchives;
- (BOOL)supportsPipelineLibraries;
- (BOOL)supportsTextureSwizzle;
- (BOOL)supportsSRGBwrites;
- (BOOL)supportsBGR10A2;
- (BOOL)supportsNonUniformThreadgroupSize;
- (BOOL)supportsSIMDGroup;
- (BOOL)supportsQuadGroup;
- (BOOL)supportsRenderToLinearTextures;
- (BOOL)supportsLinearTextureFromSharedBuffer;
- (BOOL)supportsFragmentBufferWrites;
- (BOOL)supportsReadWriteBufferArguments;
- (BOOL)supportsReadWriteTextureArguments;
- (BOOL)supportsCombinedMSAAStoreAndResolveAction;
- (BOOL)supportsLargeFramebufferConfigs;
- (BOOL)supportsLayeredRendering;
- (BOOL)supportsBaseVertexInstanceDrawing;
- (BOOL)supportsViewportAndScissorArray;
- (BOOL)supportsSharedTextureHandles;
- (BOOL)supportsBufferWithIOSurface;
@end

#if defined(XMETAL_FDL)
@interface ContractProfileHost : NSObject {
@public
    struct {
        uint32_t maxTextureHeight2D, maxColorAttachments, maxFramebufferStorageBits, maxVertexAttributes;
        uint32_t maxVertexBuffers, maxVertexInlineDataSize, maxInterpolants, maxInterpolatedComponents;
        uint32_t maxFragmentBuffers, maxFragmentInlineDataSize, maxFragmentTextures, maxFragmentSamplers;
        uint32_t maxComputeBuffers, maxComputeTextures, maxComputeInlineDataSize, maxTotalComputeThreadsPerThreadgroup;
        uint32_t maxComputeThreadgroupMemory, maxTextureWidth2D, maxTextureLayers, maxViewportCount;
        uint32_t maxVertexAmplificationCount, maxVertexAmplificationFactor, minBufferNoCopyAlignmentBytes;
        uint32_t minConstantBufferAlignmentBytes, linearTextureAlignmentBytes, iosurfaceTextureAlignmentBytes;
        uint32_t deviceLinearReadOnlyTextureAlignmentBytes;
        uint64_t maxBufferLength;
    } _limits;
}
@end
@implementation ContractProfileHost
@end
#endif

// Wrong-class descriptor snapshots must be rejected before reading any fields.
@interface ChangedQueueDescriptor : MTLCommandQueueDescriptor
@end
@implementation ChangedQueueDescriptor
- (id)copyWithZone:(NSZone *)zone { (void)zone; return [NSObject new]; }
@end
@interface ChangedBufferDescriptor : MTLCommandBufferDescriptor
@end
@implementation ChangedBufferDescriptor
- (id)copyWithZone:(NSZone *)zone { (void)zone; return [NSObject new]; }
@end

namespace {
Events events;
xMetalDevice *openTestDevice()
{
    auto channel = std::make_unique<HostChannel>(events);
    channel->timestamp=0x10203040506;
    std::shared_ptr<Session> core;
    CHECK(Session::open(std::move(channel), core) == kIOReturnSuccess);
    return [[xMetalDevice alloc] initWithSession:std::move(core)];
}

void metadata(xMetalDevice *d)
{
    CHECK(d.hasUnifiedMemory && d.chipID == 0x44050a31 && d.registryID == UINT64_C(0x102030405060708));
    CHECK(d.maxBufferLength == 1 << 20 && !d.currentAllocatedSize);
#if defined(XMETAL_FDL)
    CHECK(d.sparseTileSizeInBytes==65536);
    checkSparseRegions((id<MTLDevice>)d);
    {
        const auto t=MTLSizeMake(8,4,2);
        const auto in=MTLSparseTextureRegionAlignmentModeInward;
        const auto out=MTLSparseTextureRegionAlignmentModeOutward;
        MTLRegion a[]={MTLRegionMake3D(1,1,1,3,2,1),MTLRegionMake3D(7,3,1,10,8,4),{}};
        [d convertSparsePixelRegions:a toTileRegions:a+1 withTileSize:t alignmentMode:out numRegions:2];
        CHECK(a[1].size.width==1 && a[2].size.width==3 && a[2].size.height==3 && a[2].size.depth==3);
        [d convertSparsePixelRegions:a toTileRegions:a withTileSize:t alignmentMode:in numRegions:1];
        CHECK(a[0].origin.x==1 && !a[0].size.width && !a[0].size.height && !a[0].size.depth);
        [d convertSparseTileRegions:a+1 toPixelRegions:a withTileSize:t numRegions:2];
        CHECK(a[0].size.width==8 && a[1].size.width==24 && a[1].size.height==12 && a[1].size.depth==6);
        a[1]=MTLRegionMake3D(NSUIntegerMax-1,0,0,2,1,1);
        auto reject=[&](auto run) {
            bool caught=false;
            @try { run(); }
            @catch (NSException *e) { caught=[e.name isEqual:NSInvalidArgumentException]; }
            CHECK(caught && a[0].size.width==8);
        };
        reject([&]{[d convertSparsePixelRegions:a toTileRegions:a withTileSize:t alignmentMode:out numRegions:2];});
        a[1]=MTLRegionMake3D(NSUIntegerMax/8,0,0,1,1,1);
        reject([&]{[d convertSparseTileRegions:a toPixelRegions:a withTileSize:t numRegions:2];});
        reject([&]{[d convertSparseTileRegions:a toPixelRegions:a withTileSize:MTLSizeMake(8,0,2) numRegions:1];});
        reject([&]{[d convertSparsePixelRegions:a toTileRegions:a withTileSize:t
                                alignmentMode:MTLSparseTextureRegionAlignmentMode(2) numRegions:1];});
        reject([&]{[d convertSparseTileRegions:a toPixelRegions:a withTileSize:t numRegions:NSUIntegerMax];});
        [d convertSparseTileRegions:a toPixelRegions:a withTileSize:t numRegions:0];
        CHECK(a[0].size.width==8);
        std::puts("PASS sparse region overlap, empty interior, zero count and five atomic rejections");
    }
    for (auto format:{MTLPixelFormatRGBA8Unorm,MTLPixelFormatBGRA8Unorm,MTLPixelFormatRGBA32Float,
                     MTLPixelFormatR32Float,MTLPixelFormatRG16Float,MTLPixelFormatRG32Float,MTLPixelFormatRGBA16Float,
                     MTLPixelFormatBGRA8Unorm_sRGB,MTLPixelFormatRGBA8Unorm_sRGB,
                     MTLPixelFormatRG16Unorm,MTLPixelFormatRGBA16Unorm,MTLPixelFormatRG16Uint,MTLPixelFormatRG32Uint}) {
        const NSUInteger cpp=format==MTLPixelFormatRGBA32Float ? 16 :
            format==MTLPixelFormatRGBA16Float || format==MTLPixelFormatRGBA16Unorm ||
            format==MTLPixelFormatRG32Float || format==MTLPixelFormatRG32Uint ? 8 : 4;
        const auto standard=[d sparseTileSizeWithTextureType:MTLTextureType2D pixelFormat:format sampleCount:1];
        CHECK(standard.depth==1 && standard.width*standard.height*cpp==65536);
        for (auto page:{MTLSparsePageSize16,MTLSparsePageSize64,MTLSparsePageSize256}) {
            const auto tile=[d sparseTileSizeWithTextureType:MTLTextureType2D pixelFormat:format
                                               sampleCount:1 sparsePageSize:page];
            const NSUInteger bytes=page==MTLSparsePageSize16 ? 16384 : page==MTLSparsePageSize64 ? 65536 : 262144;
            const auto volume=[d sparseTileSizeWithTextureType:MTLTextureType3D pixelFormat:format
                                                 sampleCount:1 sparsePageSize:page];
            CHECK(volume.depth==1 && volume.width==tile.width && volume.height==tile.height);
            CHECK(tile.depth==1 && tile.width*tile.height*cpp==bytes &&
                  [d sparseTileSizeInBytesForSparsePageSize:page]==bytes);
        }
    }
    CHECK(![d sparseTileSizeWithTextureType:MTLTextureType2D pixelFormat:MTLPixelFormatRGBA8Unorm
                                sampleCount:2].width);
    CHECK(![d sparseTileSizeWithTextureType:MTLTextureType1D pixelFormat:MTLPixelFormatRGBA8Unorm
                                sampleCount:1].width);
    CHECK(![d sparseTileSizeWithTextureType:MTLTextureType2D pixelFormat:MTLPixelFormatInvalid
                                sampleCount:1].width);
    auto *sparse=[MTLHeapDescriptor new];
    sparse.type=MTLHeapTypeSparse;
    sparse.size=65536;
    CHECK(![d newHeapWithDescriptor:sparse] && !d.currentAllocatedSize);
#endif
    auto *a = d.architecture;
    CHECK([a isKindOfClass:MTLArchitecture.class] && [a.name isEqualToString:@"Adreno 840"]);
    MTLArchitecture *duplicate = [a copy];
    CHECK([duplicate.name isEqualToString:a.name]);
    CHECK(d.sharedMemorySize && d.sharedMemorySize == NSProcessInfo.processInfo.physicalMemory);
    CHECK(!d.dedicatedMemorySize && d.supportPriorityBand && [d supportsSampleCount:1]);
    CHECK(d.readWriteTextureSupport == MTLReadWriteTextureTierNone);
    CHECK(d.maximumConcurrentCompilationTaskCount>0 &&
          d.maximumConcurrentCompilationTaskCount<=NSProcessInfo.processInfo.activeProcessorCount);
    CHECK(d.featureProfile == 1);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CHECK([d supportsFamily:MTLGPUFamilyApple1] && [d supportsFamily:MTLGPUFamilyApple2] &&
          [d supportsFamily:MTLGPUFamilyApple3] &&
          [d supportsFamily:MTLGPUFamilyCommon1] && [d supportsFamily:MTLGPUFamilyCommon2] &&
          [d supportsFamily:MTLGPUFamilyCommon3]);
    CHECK(![d supportsFamily:MTLGPUFamilyApple4] && ![d supportsFamily:MTLGPUFamilyApple5] &&
          ![d supportsFamily:MTLGPUFamilyApple6] && ![d supportsFamily:MTLGPUFamilyApple7] &&
          ![d supportsFamily:MTLGPUFamilyApple8] && ![d supportsFamily:MTLGPUFamilyApple9] &&
          ![d supportsFamily:MTLGPUFamilyMetal3] && ![d supportsFamily:MTLGPUFamilyMetal4]);
    for (NSUInteger set : {0UL, 1UL, 2UL, 3UL, 4UL, 5UL, 6UL, 7UL, 8UL, 9UL, 10UL, 12UL, 13UL, 14UL}) {
        CHECK([(id<MTLDevice>)d supportsFeatureSet:(MTLFeatureSet)set]);
        CHECK([d deviceOrFeatureProfileSupportsFeatureSet:set]);
    }
    for (NSUInteger set : {11UL, 15UL, 16UL, 10000UL}) {
        CHECK(![(id<MTLDevice>)d supportsFeatureSet:(MTLFeatureSet)set]);
        CHECK(![d deviceOrFeatureProfileSupportsFeatureSet:set]);
    }
#pragma clang diagnostic pop
    CHECK(d.isFramebufferReadSupported && d.supportsProgrammableBlending);
    CHECK(d.supportsArgumentBuffers && !d.supportsArgumentBuffersTier2);
    CHECK(d.supportsMemorylessRenderTargets && !d.supportsBufferlessClientStorageTexture &&
          !d.supportsExtendedXR10Formats &&
          !d.supportsYCBCRFormats && !d.supportsTileShaders && !d.supportsImageBlocks &&
          !d.supportsMeshShaders && !d.supportsBinaryArchives && !d.supportsPipelineLibraries);
    CHECK(d.supportsTextureSwizzle && d.supportsSRGBwrites && d.supportsBGR10A2 &&
          d.supportsNonUniformThreadgroupSize && d.supportsSIMDGroup && d.supportsQuadGroup &&
          d.supportsRenderToLinearTextures && d.supportsLinearTextureFromSharedBuffer &&
          d.supportsFragmentBufferWrites && d.supportsReadWriteBufferArguments &&
          d.supportsReadWriteTextureArguments && d.supportsCombinedMSAAStoreAndResolveAction &&
          d.supportsLargeFramebufferConfigs && !d.supportsLayeredRendering &&
          d.supportsBaseVertexInstanceDrawing && !d.supportsViewportAndScissorArray &&
          d.supportsSharedTextureHandles && d.supportsBufferWithIOSurface);
#if defined(XMETAL_FDL)
    {
        auto *prof = [ContractProfileHost new];
        constexpr sm8850gpu::compute::Limits compute{256, 32, 1, 8192, 1024};
        CHECK(profile::limits(prof, ContractProfileHost.class, d.maxBufferLength, compute));
        CHECK(prof->_limits.maxTextureLayers == 2048);
        CHECK(prof->_limits.maxViewportCount == 1);
        CHECK(prof->_limits.maxFramebufferStorageBits == 256);
    }
#endif
    CHECK(![d conformsToProtocol:@protocol(MTLDevice)]);
    CHECK(!contract::complete(xMetalDevice.class, @protocol(MTLDevice)));
    CHECK(!contract::complete(xMetalDevice.class, nil));
    CHECK(contract::complete(NSString.class, @protocol(NSCopying)));
    CHECK(contract::complete(NSString.class, @protocol(NSObject)));
    CHECK(!contract::complete(NSString.class, @protocol(MTLDevice)));
    CHECK(contract::sameResult("^v", "^{Opaque=}"));
    CHECK(!contract::sameResult("^v", "^{Concrete=I}") && !contract::sameResult("^v", "^@"));
    CHECK(!contract::sameType("^v", "^{Opaque=}"));
    CHECK(!contract::sameType("@?", "@") && !contract::sameType("^@", "@"));
    CHECK(contract::sameType("@", "@\"NSString\""));
    auto *pipeline = [MTLRenderPipelineDescriptor new];
    CHECK(pipeline.rasterSampleCount == 1 && [d supportsTextureSampleCount:pipeline.rasterSampleCount]);
    CHECK(pipeline.maxVertexAmplificationCount == 1 &&
          [d supportsVertexAmplificationCount:pipeline.maxVertexAmplificationCount]);
    for (NSUInteger n : {0UL, 2UL, 3UL, 4UL, 8UL, 16UL, NSUIntegerMax}) {
#if defined(XMETAL_FDL)
        const bool supported = n==2 || n==4;
#else
        const bool supported = false;
#endif
        CHECK([d supportsTextureSampleCount:n] == supported && [d supportsSampleCount:n] == supported);
        CHECK(![d supportsVertexAmplificationCount:n]);
    }
    CHECK(!d.programmableSamplePositionsSupported && !d.rasterOrderGroupsSupported);
    CHECK(!d.supports32BitMSAA && d.supports32BitFloatFiltering && d.supportsQueryTextureLOD);
#if defined(XMETAL_FDL)
    // Ordinary 2x/4x MSAA works even with the extended 32-bit family unavailable.
    for (NSUInteger samples : {2UL, 4UL}) @autoreleasepool {
        auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                   width:64 height:64 mipmapped:NO];
        td.textureType = MTLTextureType2DMultisample;
        td.storageMode = MTLStorageModePrivate;
        td.sampleCount = samples;
        td.usage = MTLTextureUsageRenderTarget;
        CHECK([d newTextureWithDescriptor:td].sampleCount == samples);
        unsigned allocated = 0;
        for (auto fmt : {MTLPixelFormatR32Uint, MTLPixelFormatR32Sint, MTLPixelFormatRG32Uint,
                         MTLPixelFormatRG32Sint, MTLPixelFormatRGBA32Uint, MTLPixelFormatRGBA32Sint}) {
            td.pixelFormat = fmt;
            if ([d newTextureWithDescriptor:td]) ++allocated;
        }
        CHECK(allocated < 6 && !d.supports32BitMSAA);
    }
#endif
    CHECK(!d.supportsPullModelInterpolation && !d.supportsShaderBarycentricCoordinates);
    CHECK(!d.supportsDynamicLibraries && !d.supportsRenderDynamicLibraries);
    CHECK(!d.supportsFunctionPointers && !d.supportsFunctionPointersFromRender);
    CHECK(!d.supportsPrimitiveMotionBlur && !d.supportsRaytracing && !d.supportsRaytracingFromRender);
    if (@available(macOS 26.4, iOS 26.4, *)) CHECK(!d.supportsPlacementSparse);
    MTLTimestamp cpu=0,gpu=0;
    [(id<MTLDevice>)d sampleTimestamps:&cpu gpuTimestamp:&gpu];
    CHECK(cpu && gpu==0x10203040506 && [(id<MTLDevice>)d queryTimestampFrequency]==19200000);
    CHECK(d.counterSets.count==1 && [d supportsCounterSampling:MTLCounterSamplingPointAtDrawBoundary] &&
          [d supportsCounterSampling:MTLCounterSamplingPointAtDispatchBoundary] &&
          [d supportsCounterSampling:MTLCounterSamplingPointAtBlitBoundary] &&
          ![d supportsCounterSampling:MTLCounterSamplingPointAtStageBoundary] &&
          [d supportsCounterSampling:MTLCounterSamplingPointAtTileDispatchBoundary]);
    @autoreleasepool {
        auto *b = [d newBufferWithLength:4097 options:0];
        CHECK(b.allocatedSize == 8192 && d.currentAllocatedSize == b.allocatedSize);
        auto *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                    width:9 height:11 mipmapped:NO];
        td.storageMode = MTLStorageModeShared;
        td.usage = MTLTextureUsageRenderTarget;
        auto *t = [d newTextureWithDescriptor:td];
        CHECK(t && t.sampleCount == 1 && t.allocatedSize == 4096 && d.currentAllocatedSize == 12288);
        // Untracked (0x100) and WriteCombined (0x1) options on buffers and textures.
        const uint32_t sampleWord = 0x12345678u;
        auto *bu = [d newBufferWithLength:256 options:MTLResourceStorageModeShared | MTLResourceHazardTrackingModeUntracked];
        CHECK(bu && bu.storageMode == MTLStorageModeShared &&
              bu.hazardTrackingMode == MTLHazardTrackingModeUntracked &&
              bu.cpuCacheMode == MTLCPUCacheModeDefaultCache);
        auto *bwc = [d newBufferWithLength:256 options:MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined];
        CHECK(bwc && bwc.storageMode == MTLStorageModeShared &&
              bwc.cpuCacheMode == MTLCPUCacheModeWriteCombined &&
              bwc.hazardTrackingMode == MTLHazardTrackingModeTracked);
        auto *bb = [d newBufferWithBytes:&sampleWord length:sizeof(sampleWord)
                                 options:MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined |
                                         MTLResourceHazardTrackingModeUntracked];
        CHECK(bb && bb.cpuCacheMode == MTLCPUCacheModeWriteCombined &&
              bb.hazardTrackingMode == MTLHazardTrackingModeUntracked &&
              *static_cast<const uint32_t *>(bb.contents) == sampleWord);
        auto *bp = [d newBufferWithLength:256 options:MTLResourceStorageModePrivate |
                                                      MTLResourceCPUCacheModeWriteCombined |
                                                      MTLResourceHazardTrackingModeUntracked];
        CHECK(bp && bp.storageMode == MTLStorageModePrivate &&
              bp.cpuCacheMode == MTLCPUCacheModeWriteCombined &&
              bp.hazardTrackingMode == MTLHazardTrackingModeUntracked);
        auto *tOpt = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                        width:16 height:16 mipmapped:NO];
        tOpt.resourceOptions = MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined |
                               MTLResourceHazardTrackingModeUntracked;
        tOpt.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        tOpt.swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleBlue, MTLTextureSwizzleGreen,
                                                     MTLTextureSwizzleRed, MTLTextureSwizzleAlpha);
        auto *tSharedOpt = [d newTextureWithDescriptor:tOpt];
        CHECK(tSharedOpt && tSharedOpt.cpuCacheMode == MTLCPUCacheModeWriteCombined &&
              tSharedOpt.hazardTrackingMode == MTLHazardTrackingModeUntracked &&
              tSharedOpt.swizzle.red == MTLTextureSwizzleBlue);
#if defined(XMETAL_FDL)
        auto *tPriv = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                         width:16 height:16 mipmapped:NO];
        tPriv.resourceOptions = MTLResourceStorageModePrivate | MTLResourceCPUCacheModeWriteCombined |
                                MTLResourceHazardTrackingModeUntracked;
        tPriv.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
        tPriv.swizzle = MTLTextureSwizzleChannelsMake(MTLTextureSwizzleBlue, MTLTextureSwizzleGreen,
                                                      MTLTextureSwizzleRed, MTLTextureSwizzleAlpha);
        auto *tPrivTex = [d newTextureWithDescriptor:tPriv];
        CHECK(tPrivTex && tPrivTex.storageMode == MTLStorageModePrivate &&
              tPrivTex.cpuCacheMode == MTLCPUCacheModeWriteCombined &&
              tPrivTex.hazardTrackingMode == MTLHazardTrackingModeUntracked &&
              tPrivTex.swizzle.red == MTLTextureSwizzleBlue);
        auto *tMem = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                        width:16 height:16 mipmapped:NO];
        tMem.resourceOptions = MTLResourceStorageModeMemoryless | MTLResourceHazardTrackingModeUntracked;
        tMem.usage = MTLTextureUsageRenderTarget;
        auto *tMemTex = [d newTextureWithDescriptor:tMem];
        CHECK(tMemTex && tMemTex.storageMode == MTLStorageModeMemoryless &&
              tMemTex.hazardTrackingMode == MTLHazardTrackingModeUntracked);
#endif
        const NSUInteger beforeReject = d.currentAllocatedSize;
        td.sampleCount = 2;
        CHECK(![d newTextureWithDescriptor:td] && d.currentAllocatedSize == beforeReject);
        CHECK(![d newBufferWithLength:d.maxBufferLength + 1 options:0]);
        CHECK(!openTestDevice().currentAllocatedSize);
    }
    CHECK(!d.currentAllocatedSize);
}

void arraySliceCopy(xMetalDevice *d)
{
    @autoreleasepool {
        auto *ad = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                      width:16 height:4 mipmapped:NO];
        ad.textureType = MTLTextureType2DArray;
        ad.arrayLength = 3;
        ad.storageMode = MTLStorageModeShared;
        ad.usage = MTLTextureUsageShaderRead;
        auto *src = [d newTextureWithDescriptor:ad];
        auto *dst = [d newTextureWithDescriptor:ad];
        CHECK(src && dst && src.arrayLength == 3 && dst.arrayLength == 3);
        auto *q = [d newCommandQueue];
        auto *cb = [q commandBuffer];
        auto *blit = [cb blitCommandEncoder];
        [blit copyFromTexture:src sourceSlice:1 sourceLevel:0
                 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(16, 4, 1)
                    toTexture:dst destinationSlice:2 destinationLevel:0
            destinationOrigin:MTLOriginMake(0, 0, 0)];
        [blit copyFromTexture:src sourceSlice:1 sourceLevel:0
                    toTexture:dst destinationSlice:0 destinationLevel:0
                   sliceCount:2 levelCount:1];
        [blit copyFromTexture:src toTexture:dst];
        [blit endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        CHECK(cb.status == MTLCommandBufferStatusCompleted && !cb.error && cb.submittedFence == 1);
    }
}

#if defined(XMETAL_FDL)
void computeResources(xMetalDevice *d)
{
    @autoreleasepool {
        for (auto format:{MTLPixelFormatDepth16Unorm,MTLPixelFormatDepth32Float}) {
            auto descriptor=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format
                                                                             width:64 height:64 mipmapped:NO];
            descriptor.storageMode=MTLStorageModePrivate;
            descriptor.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
            CHECK([d newTextureWithDescriptor:descriptor]);
            descriptor.usage|=MTLTextureUsageShaderWrite;
            CHECK(![d newTextureWithDescriptor:descriptor]);
        }

        const float horizontal[]={0.25f,1.0f}, vertical[]={0.5f};
        auto layer=[[MTLRasterizationRateLayerDescriptor alloc] initWithSampleCount:MTLSizeMake(2,1,0)
                                                                           horizontal:horizontal vertical:vertical];
        auto descriptor=[MTLRasterizationRateMapDescriptor
            rasterizationRateMapDescriptorWithScreenSize:MTLSizeMake(256,128,0) layer:layer];
        descriptor.label=@"Compute mapping";
        id<MTLDevice> device=(id)d;
        auto map=[device newRasterizationRateMapWithDescriptor:descriptor];
        CHECK(map && map.device==device && map.layerCount==1 && [map.label isEqual:descriptor.label]);
        const auto physical=[map physicalSizeForLayer:0];
        CHECK(physical.width<256 && physical.height==64);
        const auto xy=[map mapScreenToPhysicalCoordinates:MTLCoordinate2DMake(128,72) forLayer:0];
        const auto back=[map mapPhysicalToScreenCoordinates:xy forLayer:0];
        CHECK(xy.y==36 && back.x==128 && back.y==72);
        const auto size=map.parameterBufferSizeAndAlign;
        CHECK(size.size==sizeof(xmetal::air::RateMap) && size.align==alignof(xmetal::air::RateMap));
        auto data=[device newBufferWithLength:size.size+size.align options:MTLResourceStorageModeShared];
        CHECK(data);
        [map copyParameterDataToBuffer:data offset:size.align];
        xmetal::air::RateMap table{};
        std::memcpy(&table,static_cast<uint8_t *>(data.contents)+size.align,sizeof(table));
        CHECK(table.map(0,0,128)==xy.x && table.map(0,1,72)==xy.y);
        for (auto off:{NSUInteger(1),2*size.align,NSUIntegerMax}) {
            BOOL rejected=NO;
            @try { [map copyParameterDataToBuffer:data offset:off]; }
            @catch (NSException *exception) { rejected=[exception.name isEqual:NSInvalidArgumentException]; }
            CHECK(rejected);
        }
        CHECK(![device supportsRasterizationRateMapWithLayerCount:1]);
    }
}
#endif

// Block a second thread on a full queue, then free exactly one slot.
struct Waiting {
    dispatch_semaphore_t entered = dispatch_semaphore_create(0);
    dispatch_semaphore_t returned = dispatch_semaphore_create(0);
    std::thread other;
    explicit Waiting(xMetalCommandQueue *queue) : other([this, queue] {
        @autoreleasepool {
            MTLCommandBufferDescriptor *desc = [MTLCommandBufferDescriptor new];
            dispatch_semaphore_signal(entered);
            auto *b = [queue commandBufferWithDescriptor:desc];
            CHECK(b && b.retainedReferences && b.errorOptions == MTLCommandBufferErrorOptionNone);
            CHECK(b.commandQueue == queue && b.status == MTLCommandBufferStatusNotEnqueued);
        }
        dispatch_semaphore_signal(returned);
    })
    {
        CHECK(!dispatch_semaphore_wait(entered, dispatch_time(DISPATCH_TIME_NOW, 3*NSEC_PER_SEC)));
        CHECK(dispatch_semaphore_wait(returned, dispatch_time(DISPATCH_TIME_NOW, 50*NSEC_PER_MSEC)));
    }
    void finish()
    {
        CHECK(!dispatch_semaphore_wait(returned, dispatch_time(DISPATCH_TIME_NOW, 3*NSEC_PER_SEC)));
        other.join();
    }
};

void descriptors(xMetalDevice *d)
{
    CHECK(![d newCommandQueueWithMaxCommandBufferCount:0]);
    CHECK(![d newCommandQueueWithMaxCommandBufferCount:NSUIntegerMax]);
    CHECK(![d newCommandQueueWithDescriptor:[ChangedQueueDescriptor new]]);
    auto *descriptor = [MTLCommandQueueDescriptor new];
    CHECK(descriptor.maxCommandBufferCount == 64 && !descriptor.logState);
    descriptor.maxCommandBufferCount = 0;
    CHECK(![d newCommandQueueWithDescriptor:descriptor]);
    descriptor.maxCommandBufferCount = 1;
    auto *q = [d newCommandQueueWithDescriptor:descriptor];
    descriptor.maxCommandBufferCount = 3;
    CHECK(q.device == d && ![q conformsToProtocol:@protocol(MTLCommandQueue)]);
    auto *cd = [MTLCommandBufferDescriptor new];
    auto *first = [q commandBufferWithDescriptor:cd];
    CHECK(first && first.retainedReferences && ![first conformsToProtocol:@protocol(MTLCommandBuffer)]);
    {
        NSMutableDictionary *ud = first.userDictionary;
        CHECK(ud && [ud isKindOfClass:NSMutableDictionary.class] && first.userDictionary == ud);
        ud[@"mps"] = @42;
        CHECK([first.userDictionary[@"mps"] isEqual:@42]);
        __weak id weakVal = nil;
        @autoreleasepool {
            auto *ephemeral = [[d newCommandQueueWithMaxCommandBufferCount:1] commandBuffer];
            CHECK(ephemeral && ephemeral.userDictionary != ud);
            NSObject *marker = [NSObject new];
            weakVal = marker;
            ephemeral.userDictionary[@"k"] = marker;
            CHECK(ephemeral.userDictionary[@"k"] == marker);
        }
        CHECK(!weakVal);
    }
    CHECK(![q commandBufferWithDescriptor:[ChangedBufferDescriptor new]]);
    cd.retainedReferences = NO;
    auto *other = [d newCommandQueueWithMaxCommandBufferCount:2];
    auto *borrowed = [other commandBufferWithDescriptor:cd];
    auto *direct = [other commandBufferWithUnretainedReferences];
    cd.retainedReferences = YES;
    CHECK(borrowed && direct && !borrowed.retainedReferences && !direct.retainedReferences);
    [borrowed commit];
    [direct commit];
    [direct waitUntilCompleted];
    CHECK(!borrowed.error && !direct.error && !borrowed.submittedFence && !direct.submittedFence);
    cd.errorOptions = MTLCommandBufferErrorOption(0x8000);
    CHECK(![q commandBufferWithDescriptor:cd]);
    CHECK(first.retainedReferences && first.errorOptions == MTLCommandBufferErrorOptionNone);
    [first enqueue];
    Waiting blocked(q);
    __block unsigned callbacks = 0;
    [first addScheduledHandler:^(xMetalCommandBuffer *cmd) {
        CHECK(cmd.status == MTLCommandBufferStatusScheduled && !cmd.commandQueue.commandBuffer);
        ++callbacks;
    }];
    [first addCompletedHandler:^(xMetalCommandBuffer *cmd) {
        CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.commandQueue.commandBuffer);
        ++callbacks;
    }];
    [first commit];
    [first waitUntilCompleted];
    blocked.finish();
    CHECK(callbacks == 2 && !first.submittedFence && !first.error);

    // An encoding error does not send an IB, and still releases one slot.
    cd.errorOptions=MTLCommandBufferErrorOptionEncoderExecutionStatus;
    auto ld=[MTLLogStateDescriptor new];
    ld.bufferSize=512;
    NSError *issue=nil;
    CHECK(![(id<MTLDevice>)d newLogStateWithDescriptor:ld error:&issue] && issue.code==MTLLogStateErrorInvalidSize);
    ld.bufferSize=4096;
    ld.level=MTLLogLevelError;
    cd.logState=[(id<MTLDevice>)d newLogStateWithDescriptor:ld error:&issue];
    CHECK(cd.logState && !issue);
    auto delivered=dispatch_semaphore_create(0);
    [cd.logState addLogHandler:^(NSString *,NSString *category,MTLLogLevel level,NSString *message) {
        CHECK(level==MTLLogLevelError && [category isEqual:@"CommandBuffer"] && message.length);
        dispatch_semaphore_signal(delivered);
    }];
    auto *bad = [q commandBufferWithDescriptor:cd];
    CHECK(bad.errorOptions==MTLCommandBufferErrorOptionEncoderExecutionStatus);
    auto *encoder = [bad blitCommandEncoder];
    encoder.label=@"test-blit";
    [(id<MTLBlitCommandEncoder>)encoder insertDebugSignpost:@"range"];
    auto *b = [d newBufferWithLength:4 options:0];
    [encoder fillBuffer:b range:NSMakeRange(0, 8) value:1];
    [encoder endEncoding];
    [bad commit];
    [bad waitUntilCompleted];
    CHECK(bad.status == MTLCommandBufferStatusError && bad.error && !bad.submittedFence);
    NSArray *infos=bad.error.userInfo[MTLCommandBufferEncoderInfoErrorKey];
    id<MTLCommandBufferEncoderInfo> report=infos.firstObject;
    CHECK(infos.count==1 && report.errorState==MTLCommandEncoderErrorStateFaulted &&
          [report.label isEqual:@"test-blit"] && [report.debugSignposts isEqual:@[@"range"]]);
    unsigned entries=0;
    for (id<MTLFunctionLog> e in [(id<MTLCommandBuffer>)bad logs]) {
        CHECK(e.type==MTLFunctionLogTypeValidation && [e.encoderLabel isEqual:@"test-blit"]);
        ++entries;
    }
    CHECK(entries==1 && !dispatch_semaphore_wait(delivered,dispatch_time(DISPATCH_TIME_NOW,NSEC_PER_SEC)));
    CHECK(q.commandBuffer != nil);
}

void capacity(xMetalDevice *d)
{
    auto *q = [d newCommandQueue];
    auto *held = [NSMutableArray<xMetalCommandBuffer *> array];
    for (unsigned i = 0; i < 64; ++i) {
        @autoreleasepool {
            auto *b = [q commandBuffer];
            CHECK(b);
            [held addObject:b];
        }
    }
    Waiting blocked(q);
    [held removeLastObject];
    blocked.finish();
    [held removeAllObjects];

    q = [d newCommandQueueWithMaxCommandBufferCount:2];
    xMetalCommandBuffer *second;
    @autoreleasepool {
        auto *first = [q commandBuffer];
        [first enqueue];
        second = [q commandBuffer];
        [second commit];
        CHECK(second.status == MTLCommandBufferStatusCommitted);
        (void)first.status;
    }
    [second waitUntilCompleted];
    CHECK(second.status == MTLCommandBufferStatusCompleted);
    @autoreleasepool {
        auto *left = [q commandBuffer];
        auto *right = [q commandBuffer];
        Waiting full(q);
        [right commit];
        [right waitUntilCompleted];
        full.finish();
        CHECK(left.status == MTLCommandBufferStatusNotEnqueued);
    }
}

void concurrent(xMetalDevice *d)
{
    auto *queue = [d newCommandQueueWithMaxCommandBufferCount:3];
    std::atomic<unsigned> active{0}, finished{0};
    auto *inFlight = &active, *retired = &finished;
    dispatch_apply(12, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(size_t) {
        for (unsigned i = 0; i < 32; ++i) {
            @autoreleasepool {
                auto *b = [queue commandBuffer];
                CHECK(b && inFlight->fetch_add(1) < 3);
                [b addCompletedHandler:^(xMetalCommandBuffer *cb) {
                    CHECK(cb.status == MTLCommandBufferStatusCompleted && !cb.submittedFence);
                    CHECK(inFlight->fetch_sub(1) > 0);
                    ++*retired;
                }];
                [b commit];
                [b waitUntilCompleted];
            }
        }
    });
    CHECK(!active && finished == 12 * 32);
}
}

int main()
{
    @autoreleasepool {
        auto *d = openTestDevice();
        metadata(d);
#if defined(XMETAL_FDL)
        computeResources(d);
#endif
        descriptors(d);
        capacity(d);
        concurrent(d);
        CHECK(!events.submissions && !events.waits);
        arraySliceCopy(d);
        CHECK(events.submissions == 1 && events.waits == 1);
        std::puts("PASS device, descriptors, capacity, abandonment, callbacks, errors, concurrency, array slice copies");
    }
}
