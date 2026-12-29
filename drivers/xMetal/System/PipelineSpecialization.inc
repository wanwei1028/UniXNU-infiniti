// SPDX-License-Identifier: BSD-2-Clause-Patent
namespace {
char specializationKey;

MTL4RenderPipelineColorAttachmentDescriptorArray *attachments4(MTL4PipelineDescriptor *desc)
{
    if ([desc isKindOfClass:MTL4RenderPipelineDescriptor.class])
        return ((MTL4RenderPipelineDescriptor *)desc).colorAttachments;
    if ([desc isKindOfClass:MTL4MeshRenderPipelineDescriptor.class])
        return ((MTL4MeshRenderPipelineDescriptor *)desc).colorAttachments;
    return nil;
}

MTL4PipelineDescriptor *specialize4(MTL4PipelineDescriptor *source,MTL4PipelineDescriptor *values)
{
    auto colors=attachments4(source);
    if (!colors) return nil;
    auto overrides=attachments4(values);
    MTL4PipelineDescriptor *copy=nil;
    for (unsigned i=0;i<8;++i) {
        auto a=colors[i], b=overrides[i];
        if (a.pixelFormat==MTLPixelFormatInvalid) continue;
        if (a.blendingState!=MTL4BlendStateUnspecialized && a.writeMask!=MTLColorWriteMaskUnspecialized &&
            a.sourceRGBBlendFactor!=MTLBlendFactorUnspecialized && a.sourceAlphaBlendFactor!=MTLBlendFactorUnspecialized &&
            a.destinationRGBBlendFactor!=MTLBlendFactorUnspecialized && a.destinationAlphaBlendFactor!=MTLBlendFactorUnspecialized &&
            a.rgbBlendOperation!=MTLBlendOperationUnspecialized && a.alphaBlendOperation!=MTLBlendOperationUnspecialized) continue;
        if (!copy) copy=[source copy];
        auto dst=attachments4(copy)[i];
        auto select=[&](auto original,auto replacement,auto unset,auto fallback) {
            return original!=unset ? original : b && replacement!=unset ? replacement : fallback;
        };
        dst.blendingState=select(a.blendingState,b.blendingState,MTL4BlendStateUnspecialized,MTL4BlendStateDisabled);
        dst.writeMask=select(a.writeMask,b.writeMask,MTLColorWriteMaskUnspecialized,MTLColorWriteMaskAll);
        dst.sourceRGBBlendFactor=select(a.sourceRGBBlendFactor,b.sourceRGBBlendFactor,MTLBlendFactorUnspecialized,MTLBlendFactorOne);
        dst.sourceAlphaBlendFactor=select(a.sourceAlphaBlendFactor,b.sourceAlphaBlendFactor,MTLBlendFactorUnspecialized,MTLBlendFactorOne);
        dst.destinationRGBBlendFactor=select(a.destinationRGBBlendFactor,b.destinationRGBBlendFactor,MTLBlendFactorUnspecialized,MTLBlendFactorZero);
        dst.destinationAlphaBlendFactor=select(a.destinationAlphaBlendFactor,b.destinationAlphaBlendFactor,MTLBlendFactorUnspecialized,MTLBlendFactorZero);
        dst.rgbBlendOperation=select(a.rgbBlendOperation,b.rgbBlendOperation,MTLBlendOperationUnspecialized,MTLBlendOperationAdd);
        dst.alphaBlendOperation=select(a.alphaBlendOperation,b.alphaBlendOperation,MTLBlendOperationUnspecialized,MTLBlendOperationAdd);
    }
    return copy;
}
}

@implementation xMetalRenderPipelineState (Specialization)
- (MTL4PipelineDescriptor *)newRenderPipelineDescriptorForSpecialization
{
    return [objc_getAssociatedObject(self,&specializationKey) copy];
}
@end
