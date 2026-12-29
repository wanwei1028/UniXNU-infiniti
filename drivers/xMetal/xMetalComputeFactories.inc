// SPDX-License-Identifier: BSD-2-Clause-Patent
namespace {
MTLComputePipelineDescriptor *computeSnapshot(MTLComputePipelineDescriptor *source)
{
    Class type = object_getClass([MTLComputePipelineDescriptor new]);
    if (!type || object_getClass(source) != type) return nil;
    MTLComputePipelineDescriptor *d = [source copy];
    return object_getClass(d) == type && d != source ? d : nil;
}

bool stageInputMatches(MTLStageInputOutputDescriptor *stage, NSArray<MTLAttribute *> *attributes,
                       air::ComputeStageInputs &inputs)
{
    auto expected=[MTLStageInputOutputDescriptor stageInputOutputDescriptor];
    if (!attributes.count) return !stage || [stage isEqual:expected];
    if (!stage || attributes.count>31) return false;
    for (MTLAttribute *a in attributes) {
        if (!a.active) continue;
        const auto i=a.attributeIndex;
        if (i>=31) return false;
        const auto actual=stage.attributes[i];
        const auto slot=actual.bufferIndex;
        if (slot>=31 || actual.offset>UINT16_MAX) return false;
        const auto layout=stage.layouts[slot];
        if (layout.stepFunction!=MTLStepFunctionThreadPositionInGridX ||
            layout.stepRate!=1 || layout.stride>UINT16_MAX) return false;
        const auto t=a.attributeType;
        unsigned lanes=0;
        if (t>=MTLDataTypeFloat && t<=MTLDataTypeFloat4 && actual.format==MTLAttributeFormatFloat+t-MTLDataTypeFloat)
            lanes=unsigned(t-MTLDataTypeFloat)+1;
        if (t>=MTLDataTypeUInt && t<=MTLDataTypeUInt4 && actual.format==MTLAttributeFormatUInt+t-MTLDataTypeUInt)
            lanes=unsigned(t-MTLDataTypeUInt)+1;
        if (t>=MTLDataTypeInt && t<=MTLDataTypeInt4 && actual.format==MTLAttributeFormatInt+t-MTLDataTypeInt)
            lanes=unsigned(t-MTLDataTypeInt)+1;
        air::ComputeStageInput input{uint32_t(i),uint32_t(slot),uint32_t(actual.offset),uint32_t(layout.stride),lanes};
        if (!input.valid()) return false;
        expected.attributes[i].format=actual.format;
        expected.attributes[i].bufferIndex=slot;
        expected.attributes[i].offset=actual.offset;
        expected.layouts[slot].stride=layout.stride;
        expected.layouts[slot].stepFunction=layout.stepFunction;
        expected.layouts[slot].stepRate=layout.stepRate;
        inputs.push_back(input);
    }
    if (inputs.empty()) return false;
    // Preserve the direct-buffer and ICB path for its original layout.
    const auto &v=inputs[0];
    if (attributes.count==1 && !v.attribute && !v.buffer && !v.offset && v.stride==4*v.lanes &&
        (attributes.firstObject.attributeType==MTLDataTypeFloat ||
         attributes.firstObject.attributeType==MTLDataTypeFloat4)) inputs.clear();
    return [stage isEqual:expected];
}

xMetalComputePipelineState *buildCompute(xMetalDevice *device, MTLComputePipelineDescriptor *d,
                                        MTLPipelineOption options, MTLAutoreleasedComputePipelineReflection *reflection,
                                        NSError **error)
{
    auto linked = d.linkedFunctions;
    auto fn = (xMetalFunction *)d.computeFunction;
    auto attributes = object_getClass(fn) == xMetalFunction.class ? fn.stageInputAttributes : nil;
    auto reject = [&](const char *reason, MTLLibraryError code, NSString *message) -> xMetalComputePipelineState * {
        NSError *localErr = nil;
        fail(&localErr, code, message);
        logComputePSONil(fn, localErr, reason);
        if (error) *error = localErr;
        return nil;
    };
    auto validLinked = [&](NSArray<id<MTLFunction>> *list) -> bool {
        for (id item in list) {
            if (object_getClass(item) != xMetalFunction.class || [(xMetalFunction *)item device] != device)
                return false;
        }
        return true;
    };
    if (!d) return reject("descriptor", MTLLibraryErrorUnsupported, @"Unsupported compute pipeline descriptor");
    air::ComputeStageInputs stageInputs;
    if (!stageInputMatches(d.stageInputDescriptor, attributes, stageInputs))
        return reject("stage-input", MTLLibraryErrorUnsupported, @"Unsupported compute pipeline descriptor");
    if (d.supportIndirectCommandBuffers && (!attributes.count || !stageInputs.empty()))
        return reject("icb", MTLLibraryErrorUnsupported, @"Unsupported compute pipeline descriptor");
    if (d.preloadedLibraries.count)
        return reject("preloaded-libs", MTLLibraryErrorUnsupported, @"Unsupported compute pipeline descriptor");
    if (!xMetalValidArchives(device, d.binaryArchives))
        return reject("binary-archives", MTLLibraryErrorUnsupported, @"Unsupported compute pipeline descriptor");
    if (linked.binaryFunctions.count || linked.groups.count ||
        !validLinked(linked.functions) || !validLinked(linked.privateFunctions))
        return reject("linked-functions", MTLLibraryErrorUnsupported, @"Unsupported compute pipeline descriptor");
    if (d.maxTotalThreadsPerThreadgroup > device.maxTotalComputeThreadsPerThreadgroup)
        return reject("max-threads", MTLLibraryErrorUnsupported, @"Unsupported compute pipeline descriptor");
    if ([d respondsToSelector:@selector(forwardProgressUsage)]) {
        const auto progress = d.forwardProgressUsage;
        if (progress != MTLForwardProgressUsageAutomatic && progress != MTLForwardProgressUsageWeak)
            return reject("forward-progress", MTLLibraryErrorUnsupported, @"Unsupported A840 forward progress mode");
    }
    if ([d respondsToSelector:@selector(optimizeForPersistentKernel)] && d.optimizeForPersistentKernel)
        return reject("persistent-kernel", MTLLibraryErrorUnsupported, @"A840 persistent kernel tuning is unsupported");
    if (d.shaderValidation != MTLShaderValidationDefault && d.shaderValidation != MTLShaderValidationDisabled)
        return reject("shader-validation", MTLLibraryErrorUnsupported, @"Unsupported compute pipeline descriptor");
    NSError *compileErr = nil;
    if (!xMetalCanCompile(options, d.binaryArchives, &compileErr)) {
        logComputePSONil(fn, compileErr, "can-compile");
        if (error) *error = compileErr;
        return nil;
    }
    auto state = [device newComputeState:fn stageInputs:stageInputs error:error];
    if (!state) return nil;
    // An explicit descriptor maximum must match the kernel declaration.
    // A zero on either side leaves the other bound in effect.
    const auto declared = state.declaredKernelThreadLimit;
    if (declared && d.maxTotalThreadsPerThreadgroup && d.maxTotalThreadsPerThreadgroup != declared)
        return reject("kernel-max-threads", MTLLibraryErrorUnsupported,
                      @"Descriptor threadgroup limit does not match the kernel declaration");
    if ((linked.functions.count || linked.privateFunctions.count) && ![state configureGeneralLinks:linked])
        return reject("visible-compute", MTLLibraryErrorUnsupported, @"Invalid visible compute definitions");
    const auto required = d.requiredThreadsPerThreadgroup;
    if (state.isIndirectCompute) {
        if (![state configureIndirectMaxThreads:d.maxTotalThreadsPerThreadgroup
                                       required:required
                                multipleOfWidth:d.threadGroupSizeIsMultipleOfThreadExecutionWidth])
            return reject("indirect-workgroup", MTLLibraryErrorUnsupported,
                          @"Descriptor does not match the compiled A840 workgroup");
    } else if (state.isGeneralCompute) {
        if (![state configureGeneralMaxThreads:d.maxTotalThreadsPerThreadgroup
                                      required:required
                               multipleOfWidth:d.threadGroupSizeIsMultipleOfThreadExecutionWidth])
            return reject("general-workgroup", MTLLibraryErrorUnsupported,
                          @"Descriptor does not match the compiled A840 workgroup");
    } else {
        const auto actual = state.requiredThreadsPerThreadgroup;
        if (((required.width || required.height || required.depth) &&
             (required.width != actual.width || required.height != actual.height || required.depth != actual.depth)) ||
            (d.maxTotalThreadsPerThreadgroup && state.maxTotalThreadsPerThreadgroup > d.maxTotalThreadsPerThreadgroup) ||
            (d.threadGroupSizeIsMultipleOfThreadExecutionWidth &&
             (!state.threadExecutionWidth || state.maxTotalThreadsPerThreadgroup % state.threadExecutionWidth)))
            return reject("workgroup", MTLLibraryErrorUnsupported,
                          @"Descriptor does not match the compiled A840 workgroup");
    }
    state.label = d.label;
    state.supportIndirectCommandBuffers = d.supportIndirectCommandBuffers;
    if (reflection && options) {
        NSError *refErr = nil;
        *reflection = xMetalComputeReflection((id)d.computeFunction, options, &refErr);
        if (!*reflection) {
            logComputePSONil(fn, refErr, "reflection");
            if (error) *error = refErr;
            return nil;
        }
    }
    return state;
}
}

@implementation xMetalDevice (ComputePipelineFactories)
- (xMetalComputePipelineState *)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)descriptor
    error:(NSError **)error
{
    return [self newComputePipelineStateWithDescriptor:descriptor options:MTLPipelineOptionNone
                                          reflection:nil error:error];
}
- (xMetalComputePipelineState *)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)descriptor
    options:(MTLPipelineOption)options reflection:(MTLAutoreleasedComputePipelineReflection *)reflection
    error:(NSError **)error
{
    if (reflection) *reflection = nil;
    return buildCompute(self, computeSnapshot(descriptor), options, reflection, error);
}
- (void)newComputePipelineStateWithDescriptor:(MTLComputePipelineDescriptor *)descriptor
    options:(MTLPipelineOption)options completionHandler:(xMetalComputeReflectionCompletion)completion
{
    if (!completion) [NSException raise:NSInvalidArgumentException format:@"Missing compute completion"];
    auto snapshot = computeSnapshot(descriptor);
    xMetalCompileAsync(^dispatch_block_t {
        NSError *error = nil;
        MTLComputePipelineReflection *reflection=nil;
        auto state = buildCompute(self, snapshot, options, &reflection, &error);
        if (!state && !error) fail(&error, MTLLibraryErrorInternal, @"Could not allocate compute state");
        return ^{ completion(state, reflection, error); };
    });
}
- (xMetalComputePipelineState *)newComputePipelineStateWithFunction:(xMetalFunction *)function
    options:(MTLPipelineOption)options reflection:(MTLAutoreleasedComputePipelineReflection *)reflection
    error:(NSError **)error
{
    if (reflection) *reflection = nil;
    if (!xMetalCanCompile(options,nil,error)) return nil;
    if (object_getClass(function) != xMetalFunction.class) {
        fail(error, MTLLibraryErrorUnsupported, @"Expected a native compute function");
        return nil;
    }
    auto state=[self newComputePipelineStateWithFunction:function error:error];
    if (state && reflection && options) {
        *reflection=xMetalComputeReflection(function,options,error);
        if (!*reflection) return nil;
    }
    return state;
}
- (void)newComputePipelineStateWithFunction:(xMetalFunction *)function
    completionHandler:(xMetalComputeCompletion)completion
{
    if (!completion) [NSException raise:NSInvalidArgumentException format:@"Missing compute completion"];
    [self newComputePipelineStateWithFunction:function options:MTLPipelineOptionNone
        completionHandler:^(xMetalComputePipelineState *state, MTLComputePipelineReflection *, NSError *error) {
            completion(state, error);
        }];
}
- (void)newComputePipelineStateWithFunction:(xMetalFunction *)function
    options:(MTLPipelineOption)options completionHandler:(xMetalComputeReflectionCompletion)completion
{
    if (!completion) [NSException raise:NSInvalidArgumentException format:@"Missing compute completion"];
    // A function owns its library and immutable specialization bindings.
    xMetalCompileAsync(^dispatch_block_t {
        NSError *error = nil;
        MTLComputePipelineReflection *reflection=nil;
        auto state = [self newComputePipelineStateWithFunction:function options:options
                                                    reflection:&reflection error:&error];
        if (!state && !error) fail(&error, MTLLibraryErrorInternal, @"Could not allocate compute state");
        return ^{ completion(state, reflection, error); };
    });
}
@end
