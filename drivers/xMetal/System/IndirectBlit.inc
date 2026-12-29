// SPDX-License-Identifier: BSD-2-Clause-Patent
@implementation xMetalBlitCommandEncoder (Indirect)
- (BOOL)validateIndirect:(xMetalIndirectCommandBuffer *)buffer range:(NSRange)r
{
    [self checkActive];
    if (object_getClass(buffer)==xMetalIndirectCommandBuffer.class && buffer.device==(id)self.device &&
        [buffer validRange:r]) return YES;
    [_owner recordEncoderError:kIOReturnBadArgument];
    return NO;
}
- (void)recordIndirect:(xMetalReplay)block
{
    @synchronized (_owner) {
        [_owner stageWork:[xMetalIndirectWork replay:block] error:kIOReturnSuccess];
    }
}
- (void)resetCommandsInBuffer:(xMetalIndirectCommandBuffer *)buffer withRange:(NSRange)range
{
    if (![self validateIndirect:buffer range:range]) return;
    [self recordIndirect:^IOReturn(xMetalIndirectWork *,Session::Batch &) {
        [buffer resetWithRange:range];
        return kIOReturnSuccess;
    }];
}
- (void)copyIndirectCommandBuffer:(xMetalIndirectCommandBuffer *)source sourceRange:(NSRange)range
                      destination:(xMetalIndirectCommandBuffer *)destination destinationIndex:(NSUInteger)index
{
    if (![self validateIndirect:source range:range] ||
        ![self validateIndirect:destination range:NSMakeRange(index,range.length)]) return;
    auto a=source.descriptor,b=destination.descriptor;
    if (a.commandTypes!=b.commandTypes || a.inheritPipelineState!=b.inheritPipelineState ||
        a.inheritBuffers!=b.inheritBuffers || a.supportColorAttachmentMapping!=b.supportColorAttachmentMapping ||
        a.maxVertexBufferBindCount!=b.maxVertexBufferBindCount ||
        a.maxFragmentBufferBindCount!=b.maxFragmentBufferBindCount ||
        a.maxKernelBufferBindCount!=b.maxKernelBufferBindCount || a.supportDynamicAttributeStride!=b.supportDynamicAttributeStride ||
        a.maxObjectBufferBindCount!=b.maxObjectBufferBindCount || a.maxMeshBufferBindCount!=b.maxMeshBufferBindCount ||
        a.maxObjectThreadgroupMemoryBindCount!=b.maxObjectThreadgroupMemoryBindCount ||
        a.maxKernelThreadgroupMemoryBindCount!=b.maxKernelThreadgroupMemoryBindCount ||
        a.inheritDepthStencilState!=b.inheritDepthStencilState || a.inheritDepthBias!=b.inheritDepthBias ||
        a.inheritDepthClipMode!=b.inheritDepthClipMode || a.inheritCullMode!=b.inheritCullMode ||
        a.inheritFrontFacingWinding!=b.inheritFrontFacingWinding || a.inheritTriangleFillMode!=b.inheritTriangleFillMode) {
        [_owner recordEncoderError:kIOReturnBadArgument];
        return;
    }
    [self recordIndirect:^IOReturn(xMetalIndirectWork *,Session::Batch &) {
        return [destination copyFrom:source range:range index:index];
    }];
}
- (void)optimizeIndirectCommandBuffer:(xMetalIndirectCommandBuffer *)buffer withRange:(NSRange)range
{
    if (![self validateIndirect:buffer range:range] || !range.length) return;
    [self recordIndirect:^IOReturn(xMetalIndirectWork *,Session::Batch &) {
        [buffer optimize];
        return kIOReturnSuccess;
    }];
}
@end
