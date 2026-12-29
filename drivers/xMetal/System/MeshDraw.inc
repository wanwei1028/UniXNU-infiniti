// SPDX-License-Identifier: BSD-2-Clause-Patent
- (void)recordMesh:(MTLSize)grid object:(MTLSize)o mesh:(MTLSize)m indirect:(xMetalBuffer *)buffer offset:(NSUInteger)offset
{
    [self checkActive];
    if (!_state.meshExport || o.width!=1 || o.height!=1 || o.depth!=1 ||
        m.width!=_state.meshVertices || m.height!=1 || m.depth!=1 ||
        grid.width>air::MeshProgram::maxGroups/_state.meshChildGroups || grid.height>1 || grid.depth>1) {
        [_owner recordEncoderError:kIOReturnUnsupported];
        return;
    }
    if (!grid.width || !grid.height || !grid.depth) return;
    const auto n=buffer ? air::MeshProgram::maxGroups : uint32_t(grid.width)*_state.meshChildGroups;
    [self recordDraw:MTLPrimitiveTypeTriangle start:0 count:3 instances:1 base:0 indices:nil width:0 offset:0
              vertex:0 meshGroups:n grid:buffer gridOffset:offset patch:NO];
}
- (void)drawMeshThreadgroups:(MTLSize)groups threadsPerObjectThreadgroup:(MTLSize)o threadsPerMeshThreadgroup:(MTLSize)m
{
    [self recordMesh:groups object:o mesh:m indirect:nil offset:0];
}
- (void)drawMeshThreads:(MTLSize)threads threadsPerObjectThreadgroup:(MTLSize)o threadsPerMeshThreadgroup:(MTLSize)m
{
    [self recordMesh:threads object:o mesh:m indirect:nil offset:0];
}
- (void)drawMeshThreadgroupsWithIndirectBuffer:(id<MTLBuffer>)buffer indirectBufferOffset:(NSUInteger)offset
                   threadsPerObjectThreadgroup:(MTLSize)o threadsPerMeshThreadgroup:(MTLSize)m
{
    [self checkActive];
    if (object_getClass(buffer)!=xMetalBuffer.class || buffer.device!=(id)_device || (offset&3) ||
        offset>buffer.length || buffer.length-offset<3*sizeof(uint32_t)) {
        [_owner recordEncoderError:kIOReturnBadArgument];
        return;
    }
    [self recordMesh:MTLSizeMake(1,1,1) object:o mesh:m indirect:(xMetalBuffer *)buffer offset:offset];
}
