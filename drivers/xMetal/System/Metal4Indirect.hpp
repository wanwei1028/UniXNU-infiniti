// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once

namespace xmetal::driver {
// An ICB can change after recording, or be populated by a preceding copy.
// Carry the Metal 4 submission's residency through to the native visitor.
inline char indirectResidencyKey4, indirectPipelineKey4;
inline void setIndirectResidency4(id encoder, NSSet *resident)
{
    objc_setAssociatedObject(encoder,&indirectResidencyKey4,resident,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
inline NSSet *indirectResidency4(id encoder)
{
    return objc_getAssociatedObject(encoder,&indirectResidencyKey4);
}
inline bool indirectArguments4(NSSet *resident,xMetalDevice *device,xMetalBuffer *buffer,
                               NSUInteger offset,NSUInteger size)
{
    if (!resident) return indirectArguments(device,buffer,offset,size);
    // Metal 4 resolves the address against the committed set, including
    // live heap members. Bounds are relative to the allocation, not a page.
    return object_getClass(buffer)==xMetalBuffer.class && buffer.device==device &&
           [resident containsObject:buffer] && buffer.backing && !buffer.isAliasable &&
           (buffer.storageMode==MTLStorageModeShared || buffer.storageMode==MTLStorageModePrivate) &&
           !(offset&3) && offset<=buffer.length && size<=buffer.length-offset;
}
template<class Arguments>
inline IOReturn readIndirect4(Session::Batch &batch,NSSet *resident,xMetalBuffer *buffer,
                              NSUInteger offset,Arguments &out,bool canSplit)
{
    if (!resident)
        return batch.readIndirect(buffer.backing,offset,out) ? kIOReturnSuccess : kIOReturnBadArgument;
    if (!buffer.backing || buffer.isAliasable) return kIOReturnBadArgument;
    // Follow complete earlier copies. A GPU writer or a partial update must
    // retire before reading. Never split an already-started render pass.
    if (batch.hasPendingWrite(buffer.backing,offset,sizeof(out)))
        return canSplit ? kXMetalBatchSplitRequired : kIOReturnBadArgument;
    return batch.readBuildInput(buffer.backing,offset,&out,sizeof(out)) ? kIOReturnSuccess : kIOReturnBadArgument;
}
inline void markIndirectPipeline4(id pipeline, BOOL enabled)
{
    if (pipeline) objc_setAssociatedObject(pipeline,&indirectPipelineKey4,@(enabled),OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}
inline bool validIndirectCommand4(NSSet *resident, const IndirectCommand &c, id inherited)
{
    if (!resident) return true;
    id pipeline=c.pipeline ?: inherited;
    if (!pipeline || (c.pipeline && ![resident containsObject:c.pipeline])) return false;
    NSNumber *enabled=objc_getAssociatedObject(pipeline,&indirectPipelineKey4);
    if (enabled && !enabled.boolValue) return false;
    const auto bound=[&](xMetalBuffer *buffer) {
        return !buffer || ([resident containsObject:buffer] && buffer.backing && !buffer.isAliasable);
    };
    if (!bound(c.indices)) return false;
    for (unsigned i=0;i<31;++i) {
        if (!bound(c.first[i].buffer) || !bound(c.fragment[i].buffer) ||
            (c.mesh && (!bound(c.mesh->object[i].buffer) || !bound(c.mesh->mesh[i].buffer)))) return false;
    }
    return true;
}
} // namespace xmetal::driver
