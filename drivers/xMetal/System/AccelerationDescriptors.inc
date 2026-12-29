// SPDX-License-Identifier: BSD-2-Clause-Patent
namespace {
xMetalBuffer *residentBuffer(NSSet *,MTLGPUAddress,NSUInteger &);
}

namespace xmetal::bvh {
inline MTLAccelerationStructureDescriptor *snapshot(MTLAccelerationStructureDescriptor *desc)
{
    MTLAccelerationStructureDescriptor *copy=[desc copy];
    if ([desc isKindOfClass:MTLPrimitiveAccelerationStructureDescriptor.class]) {
        auto p=(MTLPrimitiveAccelerationStructureDescriptor *)copy;
        if (p.geometryDescriptors) p.geometryDescriptors=[[NSArray alloc] initWithArray:p.geometryDescriptors copyItems:YES];
    } else if ([desc isKindOfClass:MTL4PrimitiveAccelerationStructureDescriptor.class]) {
        auto p=(MTL4PrimitiveAccelerationStructureDescriptor *)copy;
        if (p.geometryDescriptors) p.geometryDescriptors=[[NSArray alloc] initWithArray:p.geometryDescriptors copyItems:YES];
    } else if ([desc isKindOfClass:MTLInstanceAccelerationStructureDescriptor.class]) {
        auto p=(MTLInstanceAccelerationStructureDescriptor *)copy;
        p.instancedAccelerationStructures=[p.instancedAccelerationStructures copy];
    }
    return copy;
}
inline size_t instanceSize(MTLAccelerationStructureInstanceDescriptorType type)
{
    switch (type) {
        case MTLAccelerationStructureInstanceDescriptorTypeDefault: return sizeof(MTLAccelerationStructureInstanceDescriptor);
        case MTLAccelerationStructureInstanceDescriptorTypeUserID: return sizeof(MTLAccelerationStructureUserIDInstanceDescriptor);
        case MTLAccelerationStructureInstanceDescriptorTypeIndirect: return sizeof(MTLIndirectAccelerationStructureInstanceDescriptor);
        default: return 0;
    }
}
inline MTLAccelerationStructureDescriptor *shape(MTLAccelerationStructureDescriptor *desc)
{
    if ([desc isKindOfClass:MTL4PrimitiveAccelerationStructureDescriptor.class]) {
        auto p=(MTL4PrimitiveAccelerationStructureDescriptor *)desc;
        auto out=[MTLPrimitiveAccelerationStructureDescriptor descriptor];
        auto list=[NSMutableArray array];
        out.usage=p.usage;
        out.motionKeyframeCount=p.motionKeyframeCount;
        for (MTL4AccelerationStructureGeometryDescriptor *g in p.geometryDescriptors) {
            MTLAccelerationStructureGeometryDescriptor *copy;
            if ([g isKindOfClass:MTL4AccelerationStructureTriangleGeometryDescriptor.class]) {
                auto a=(MTL4AccelerationStructureTriangleGeometryDescriptor *)g;
                auto t=[MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
                t.vertexStride=a.vertexStride;
                t.vertexFormat=a.vertexFormat;
                t.indexType=a.indexType;
                t.triangleCount=a.triangleCount;
                t.transformationMatrixLayout=a.transformationMatrixLayout;
                copy=t;
            } else if ([g isKindOfClass:MTL4AccelerationStructureBoundingBoxGeometryDescriptor.class]) {
                auto a=(MTL4AccelerationStructureBoundingBoxGeometryDescriptor *)g;
                auto b=[MTLAccelerationStructureBoundingBoxGeometryDescriptor descriptor];
                b.boundingBoxCount=a.boundingBoxCount;
                b.boundingBoxStride=a.boundingBoxStride;
                copy=b;
            } else return nil;
            if (g.primitiveDataBuffer.bufferAddress && !g.primitiveDataElementSize) return nil;
            copy.primitiveDataElementSize=g.primitiveDataElementSize;
            copy.primitiveDataStride=g.primitiveDataStride;
            copy.intersectionFunctionTableOffset=g.intersectionFunctionTableOffset;
            copy.opaque=g.opaque;
            copy.allowDuplicateIntersectionFunctionInvocation=g.allowDuplicateIntersectionFunctionInvocation;
            [list addObject:copy];
        }
        out.geometryDescriptors=list;
        return out;
    }
    auto instance=[&](auto t,NSUInteger count)->MTLInstanceAccelerationStructureDescriptor * {
        if (t.instanceDescriptorType!=MTLAccelerationStructureInstanceDescriptorTypeIndirect) return nil;
        auto p=[MTLInstanceAccelerationStructureDescriptor descriptor];
        p.usage=t.usage;
        p.instanceDescriptorType=t.instanceDescriptorType;
        p.instanceDescriptorStride=t.instanceDescriptorStride?:instanceSize(t.instanceDescriptorType);
        p.instanceCount=count;
        p.instanceTransformationMatrixLayout=t.instanceTransformationMatrixLayout;
        return p;
    };
    if ([desc isKindOfClass:MTL4InstanceAccelerationStructureDescriptor.class]) {
        auto t=(MTL4InstanceAccelerationStructureDescriptor *)desc;
        return t.motionTransformBuffer.bufferAddress?nil:instance(t,t.instanceCount);
    }
    if ([desc isKindOfClass:MTL4IndirectInstanceAccelerationStructureDescriptor.class]) {
        auto t=(MTL4IndirectInstanceAccelerationStructureDescriptor *)desc;
        return t.motionTransformBuffer.bufferAddress?nil:instance(t,t.maxInstanceCount);
    }
    if ([desc isKindOfClass:MTLIndirectInstanceAccelerationStructureDescriptor.class]) {
        auto t=(MTLIndirectInstanceAccelerationStructureDescriptor *)desc;
        if (t.motionTransformBuffer || t.instanceCountBufferOffset%4) return nil;
        auto p=instance(t,t.maxInstanceCount);
        p.instanceDescriptorBuffer=t.instanceDescriptorBuffer;
        p.instanceDescriptorBufferOffset=t.instanceDescriptorBufferOffset;
        return p;
    }
    return desc;
}
inline xMetalBuffer *resolve(NSSet *resident,MTL4BufferRange r,NSUInteger &offset)
{
    auto b=residentBuffer(resident,r.bufferAddress,offset);
    if (!b || !r.length || (r.length!=UINT64_MAX && r.length>b.length-offset)) return nil;
    return b;
}
}
