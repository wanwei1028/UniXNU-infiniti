// SPDX-License-Identifier: BSD-2-Clause-Patent
// Included in xMetalRender.mm. Reuse the synchronous descriptor validation,
// native compiler and device-owned program cache.
#import "System/BindingReflection.h"
@implementation xMetalRenderPipelineState (BindingReflection)
- (MTLRenderPipelineReflection *)reflection { return objc_getAssociatedObject(self,@selector(reflection)); }
@end

@implementation xMetalDevice (RenderPipelineFactories)
- (xMetalRenderPipelineState *)newRenderPipelineStateWithDescriptor:(NSObject<NSCopying> *)descriptor
    options:(MTLPipelineOption)options reflection:(MTLAutoreleasedRenderPipelineReflection *)reflection
    error:(NSError **)error
{
    if (reflection) *reflection = nil;
    if (!options) return [self newRenderPipelineStateWithDescriptor:descriptor error:error];
    const bool local=object_getClass(descriptor)==xMetalRenderPipelineDescriptor.class;
    NSObject<NSCopying> *p=local ? (id)snapshot(descriptor,[xMetalRenderPipelineDescriptor new]) :
                                  (id)snapshot(descriptor,[MTLRenderPipelineDescriptor new]);
    if (!xMetalCanCompile(options,local ? nil : [(MTLRenderPipelineDescriptor *)p binaryArchives],error)) return nil;
    auto state=[self newRenderPipelineStateWithDescriptor:p error:error];
    if (!state || !reflection) return state;
    *reflection=xMetalRenderReflection((id)[(MTLRenderPipelineDescriptor *)p vertexFunction],
                                        (id)[(MTLRenderPipelineDescriptor *)p fragmentFunction],
                                        nil,nil,nil,options,error);
    return *reflection ? state : nil;
}
- (void)newRenderPipelineStateWithDescriptor:(NSObject<NSCopying> *)descriptor
    completionHandler:(xMetalRenderCompletion)completion
{
    if (!completion) [NSException raise:NSInvalidArgumentException format:@"Missing render completion"];
    [self newRenderPipelineStateWithDescriptor:descriptor options:MTLPipelineOptionNone
        completionHandler:^(xMetalRenderPipelineState *state, MTLRenderPipelineReflection *, NSError *error) {
            completion(state, error);
        }];
}
- (void)newRenderPipelineStateWithDescriptor:(NSObject<NSCopying> *)descriptor
    options:(MTLPipelineOption)options completionHandler:(xMetalRenderReflectionCompletion)completion
{
    if (!completion) [NSException raise:NSInvalidArgumentException format:@"Missing render completion"];
    // Capture on the calling thread. A caller may mutate or dispose of the
    // descriptor and its vertex layout as soon as this selector returns.
    NSObject<NSCopying> *captured = nil;
    if (xMetalCanCompile(options)) {
        if (object_getClass(descriptor) == xMetalRenderPipelineDescriptor.class)
            captured = snapshot(descriptor, [xMetalRenderPipelineDescriptor new]);
        else captured = snapshot(descriptor, [MTLRenderPipelineDescriptor new]);
    }
    xMetalCompileAsync(^dispatch_block_t {
        NSError *error = nil;
        xMetalRenderPipelineState *state = nil;
        MTLRenderPipelineReflection *reflection=nil;
        if (!captured)
            reject(&error, MTLLibraryErrorUnsupported, @"Unsupported render descriptor or compiler options");
        else state = [self newRenderPipelineStateWithDescriptor:captured options:options reflection:&reflection error:&error];
        if (!state && !error) reject(&error, MTLLibraryErrorInternal, @"Could not allocate render state");
        return ^{ completion(state, reflection, error); };
    });
}
@end
