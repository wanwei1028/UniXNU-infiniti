// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import "RecordedWork.hpp"
#import <objc/runtime.h>

namespace xmetal::driver {
struct IndirectBinding {
    xMetalBuffer *buffer=nil;
    NSUInteger offset=0, stride=MTLAttributeStrideStatic;
};
struct IndirectMeshInputs {
    IndirectBinding object[31],mesh[31];
    NSUInteger memory[31]{};
};
struct IndirectCommand {
    MTLIndirectCommandType type{};
    id pipeline=nil;
    IndirectBinding first[31], fragment[31];
    MTLSize grid{}, threads{}, imageblock{};
    MTLSize meshThreads{};
    std::shared_ptr<IndirectMeshInputs> mesh;
    id depthStencil=nil;
    MTLCullMode cull=MTLCullModeNone;
    MTLWinding winding=MTLWindingClockwise;
    MTLTriangleFillMode fill=MTLTriangleFillModeFill;
    MTLDepthClipMode clip=MTLDepthClipModeClip;
    float bias=0, slope=0, clamp=0;
    IndirectMeshInputs &meshInputs() {
        if (!mesh) mesh=std::make_shared<IndirectMeshInputs>();
        else if (mesh.use_count()>1) mesh=std::make_shared<IndirectMeshInputs>(*mesh);
        return *mesh;
    }
    NSUInteger threadgroupMemory[31]{};
    MTLPrimitiveType primitive{};
    NSUInteger start=0, count=0, instances=0, base=0;
    MTLRegion stageRegion() const { return MTLRegionMake1D(start,count); }
    void stageRegion(MTLRegion r) { start=r.origin.x; count=r.size.width; }
    xMetalBuffer *indices=nil;
    MTLIndexType indexType{};
    NSInteger vertex=0;
    bool barrier=false;
};
inline bool stageRegion1D(MTLRegion r)
{
    return !r.origin.y && !r.origin.z && r.size.height==1 && r.size.depth==1 &&
           r.size.width && r.origin.x<=UINT32_MAX && r.size.width<=UINT32_MAX-r.origin.x;
}
inline bool indirectArguments(xMetalDevice *device,xMetalBuffer *buffer,NSUInteger offset,NSUInteger size)
{
    return object_getClass(buffer)==xMetalBuffer.class && buffer.device==device &&
           buffer.storageMode==MTLStorageModeShared && !buffer.heap && !(offset%4) &&
           offset<=buffer.length && size<=buffer.length-offset;
}
}
#if defined(XMETAL_DRIVER_BUNDLE)
@interface xMetalIndirectCommandBuffer : _MTLResource <MTLIndirectCommandBuffer>
#else
@interface xMetalIndirectCommandBuffer : NSObject <MTLIndirectCommandBuffer>
#endif
- (instancetype)initWithDevice:(xMetalDevice *)device descriptor:(MTLIndirectCommandBufferDescriptor *)desc
                         count:(NSUInteger)count options:(MTLResourceOptions)options;
@property(nonatomic,readonly) MTLIndirectCommandBufferDescriptor *descriptor;
- (BOOL)validRange:(NSRange)range;
- (IOReturn)visit:(NSRange)range compute:(BOOL)compute
           encode:(void (^)(const xmetal::driver::IndirectCommand &))encode;
@end

@class xMetalIndirectWork;
typedef IOReturn (^xMetalReplay)(xMetalIndirectWork *,xmetal::driver::Session::Batch &);
@interface xMetalIndirectWork : NSObject <xMetalRecordedWork>
+ (instancetype)replay:(xMetalReplay)replay;
+ (instancetype)replay:(xMetalReplay)replay maySplit:(BOOL)split;
@property(nonatomic,readonly) BOOL emitted;
- (void)recordWork:(id<xMetalRecordedWork>)work error:(IOReturn)error;
- (void)recordEncoderError:(IOReturn)error;
- (void)boundary;
@end

#include "System/Metal4Indirect.hpp"
