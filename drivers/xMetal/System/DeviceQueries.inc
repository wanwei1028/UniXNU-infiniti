// SPDX-License-Identifier: BSD-2-Clause-Patent
#if defined(XMETAL_DRIVER_BUNDLE)
- (void)initLimits
{
    if (_session)
        profile::limits(self, _MTLDevice.class, self.maxBufferLength, sm8850gpu::compute::limits(_session->info()));
}
- (const MTLTargetDeviceArch *)targetDeviceInfo { return &_archiveInfo; }
- (id)targetDeviceArchitecture { return _archiveTarget; }
- (MTLCompilerConnectionManager *)getCompilerConnectionManager:(int)mode
{
    return [super getCompilerConnectionManager:mode];
}
- (BOOL)metalAssertionsEnabled { return _xAssertions.load(); }
- (void)setMetalAssertionsEnabled:(BOOL)enabled { _xAssertions.store(enabled); }
- (NSUInteger)iosurfaceReadOnlyTextureAlignmentBytes { return profile::surfaceAlignment; }
- (id<MTLIndirectCommandBuffer>)newIndirectCommandBufferWithDescriptor:(MTLIndirectCommandBufferDescriptor *)descriptor
                                                       maxCommandCount:(NSUInteger)count
                                                               options:(MTLResourceOptions)options
{
    return [[xMetalIndirectCommandBuffer alloc] initWithDevice:self descriptor:descriptor count:count options:options];
}
- (id)newIndirectCommandBufferWithDescriptor:(MTLIndirectCommandBufferDescriptor *)descriptor
                                    maxCount:(NSUInteger)count options:(MTLResourceOptions)options
{
    return [self newIndirectCommandBufferWithDescriptor:descriptor maxCommandCount:count options:options];
}
- (id)newIndirectArgumentBufferLayoutWithStructType:(id)type { (void)type; return nil; }
- (id)newIndirectComputeCommandEncoderWithBuffer:(id)buffer { (void)buffer; return nil; }
- (id)newIndirectRenderCommandEncoderWithBuffer:(id)buffer { (void)buffer; return nil; }
- (id)newIntersectionFunctionTableWithDescriptor:(id)descriptor { (void)descriptor; return nil; }
- (id)newVisibleFunctionTableWithDescriptor:(id)descriptor { (void)descriptor; return nil; }
#else
- (BOOL)supportsBufferWithIOSurface { return YES; }
#endif
- (NSUInteger)featureProfile { return 1; }
- (BOOL)deviceOrFeatureProfileSupportsFeatureSet:(NSUInteger)set
{
    return supportsFeatureSetForCaller(set, __builtin_return_address(0));
}
- (NSUInteger)gpuCoreCount { return 6; }
- (BOOL)isFramebufferReadSupported { return YES; }
- (BOOL)supportsProgrammableBlending { return YES; }
- (BOOL)supportsNativeHardwareFP16 { return YES; }
- (NSString *)vendorName { return @"Qualcomm"; }
- (NSString *)productName { return @"Adreno 840"; }
- (NSUInteger)singleFPConfig { return 0; }
- (NSUInteger)halfFPConfig { return 0; }
- (NSUInteger)doubleFPConfig { return 0; }
- (BOOL)supportsSharedStorageTextures { return YES; }
- (BOOL)supportsBufferlessClientStorageTexture { return NO; }
- (BOOL)supportsRenderTargetTextureRotation { return NO; }
- (BOOL)supportsArgumentBuffers { return YES; }
- (BOOL)supportsArgumentBuffersTier2 { return NO; }
- (BOOL)supportsGFXIndirectCommandBuffers { return NO; }
- (BOOL)supportsCMPIndirectCommandBuffers { return NO; }
- (BOOL)supportsIndirectDrawAndDispatch { return NO; }
- (BOOL)supportsMemorylessRenderTargets { return YES; }
- (BOOL)supportsExtendedXR10Formats { return NO; }
- (BOOL)supportsYCBCRFormats { return NO; }
- (BOOL)supportsTileShaders { return NO; }
- (BOOL)supportsImageBlocks { return NO; }
- (BOOL)supportsMeshShaders { return NO; }
- (BOOL)supportsBinaryArchives { return NO; }
- (BOOL)supportsPipelineLibraries { return NO; }
- (BOOL)supportsTextureSwizzle { return YES; }
- (BOOL)supportsSRGBwrites { return YES; }
- (BOOL)supportsBGR10A2 { return YES; }
- (BOOL)supportsNonUniformThreadgroupSize { return YES; }
- (BOOL)supportsSIMDGroup { return YES; }
- (BOOL)supportsQuadGroup { return YES; }
- (BOOL)supportsRenderToLinearTextures { return YES; }
- (BOOL)supportsLinearTextureFromSharedBuffer { return YES; }
- (BOOL)supportsFragmentBufferWrites { return YES; }
- (BOOL)supportsReadWriteBufferArguments { return YES; }
- (BOOL)supportsReadWriteTextureArguments { return YES; }
- (BOOL)supportsCombinedMSAAStoreAndResolveAction { return YES; }
- (BOOL)supportsLargeFramebufferConfigs { return YES; }
- (BOOL)supportsLayeredRendering { return NO; }
- (BOOL)supportsBaseVertexInstanceDrawing { return YES; }
- (BOOL)supportsViewportAndScissorArray { return NO; }
- (BOOL)supportsSharedTextureHandles { return YES; }
