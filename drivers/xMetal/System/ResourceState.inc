// SPDX-License-Identifier: BSD-2-Clause-Patent
#if defined(XMETAL_DRIVER_BUNDLE)
@interface xMetalCommandEncoder : _MTLCommandEncoder <MTLCommandEncoder> {
@protected
    uint64_t _traceID;
    id<MTLDevice> _device;
}
#else
@interface xMetalCommandEncoder : NSObject <MTLCommandEncoder> {
@protected
    uint64_t _traceID;
    NSString *_label;
    id<MTLDevice> _device;
}
@property (copy) NSString *label;
#endif
@property (nonatomic,readonly) id<MTLDevice> device;
@property (nonatomic,readonly) uint64_t globalTraceObjectID;
- (NSUInteger)getType;
- (uint64_t)getDriverUniqueID;
- (id<MTLCommandBuffer>)commandBuffer;
@end
@implementation xMetalCommandEncoder
#if !defined(XMETAL_DRIVER_BUNDLE)
@synthesize label=_label;
#endif
@synthesize device=_device;
- (uint64_t)globalTraceObjectID
{
    if (!_traceID) _traceID = xMetalNextTraceObjectID();
    return _traceID;
}
- (NSUInteger)getType { return 0; }
- (uint64_t)getDriverUniqueID { return self.globalTraceObjectID; }
- (id<MTLCommandBuffer>)commandBuffer { return nil; }
- (void)endEncoding { [NSException raise:NSInvalidArgumentException format:@"Command encoder already ended"]; }
- (void)insertDebugSignpost:(NSString *)string { (void)string; }
- (void)pushDebugGroup:(NSString *)string { checkState(string!=nil,@"Missing group name"); }
- (void)popDebugGroup { [NSException raise:NSInvalidArgumentException format:@"No active group"]; }
- (void)barrierAfterQueueStages:(MTLStages)afterStages beforeStages:(MTLStages)beforeStages
{
    (void)afterStages; (void)beforeStages;
}
@end

@interface xMetalResourceStateCommandEncoder : xMetalCommandEncoder <MTLResourceStateCommandEncoder>
- (instancetype)initWithCommandBuffer:(xMetalCommandBuffer *)owner;
@end

@implementation xMetalResourceStateCommandEncoder {
    xMetalCommandBuffer *_owner;
    NSUInteger _depth;
}
#if !defined(XMETAL_DRIVER_BUNDLE)
- (NSString *)label { return _label; }
- (void)setLabel:(NSString *)label { _label=[label copy]; }
#endif
- (id<MTLDevice>)device { return _device; }
- (instancetype)initWithCommandBuffer:(xMetalCommandBuffer *)owner
{
    if (!owner) return nil;
#if defined(XMETAL_DRIVER_BUNDLE)
    if ((self=[super initWithCommandBuffer:owner])) {
#else
    if ((self=[super init])) {
#endif
        _traceID = xMetalNextTraceObjectID();
        [owner beginNativeEncoding];
        _owner=owner;
        _device=(id)owner.device;
    }
    return self;
}
- (NSUInteger)getType { return 6; }
- (id<MTLCommandBuffer>)commandBuffer { return (id<MTLCommandBuffer>)_owner; }
- (void)active { checkState(_owner!=nil,@"Resource state encoder already ended"); }
- (void)updateFence:(id<MTLFence>)fence { [self active]; [_owner recordFence:(id)fence update:YES]; }
- (void)waitForFence:(id<MTLFence>)fence { [self active]; [_owner recordFence:(id)fence update:NO]; }
- (void)barrierAfterQueueStages:(MTLStages)after beforeStages:(MTLStages)before
{
    [self active];
    if (after && (before&MTLStageResourceState)) [_owner recordQueueBarrier];
}
- (void)insertDebugSignpost:(NSString *)name { [self active]; [_owner recordSignpost:name]; }
- (void)pushDebugGroup:(NSString *)name
{
    [self active];
    checkState(name!=nil,@"Missing group name");
    ++_depth;
}
- (void)popDebugGroup
{
    [self active];
    checkState(_depth,@"No active group");
    --_depth;
}
- (void)endEncoding
{
    [self active];
    if (_depth) [_owner recordEncoderError:kIOReturnBadArgument];
    [_owner recordEncoderLabel:self.label];
    [_owner endNativeEncoding];
    _owner=nil;
#if defined(XMETAL_DRIVER_BUNDLE)
    [super endEncoding];
#endif
}
- (void)moveTextureMappingsFromTexture:(id<MTLTexture>)sourceTexture sourceSlice:(NSUInteger)sourceSlice
                           sourceLevel:(NSUInteger)sourceLevel sourceOrigin:(MTLOrigin)sourceOrigin
                            sourceSize:(MTLSize)sourceSize toTexture:(id<MTLTexture>)destinationTexture
                      destinationSlice:(NSUInteger)destinationSlice destinationLevel:(NSUInteger)destinationLevel
                     destinationOrigin:(MTLOrigin)destinationOrigin
{
    (void)sourceTexture; (void)sourceSlice; (void)sourceLevel; (void)sourceOrigin; (void)sourceSize;
    (void)destinationTexture; (void)destinationSlice; (void)destinationLevel; (void)destinationOrigin;
    [self active];
    [NSException raise:NSInvalidArgumentException format:@"Sparse texture mappings are not supported"];
}
- (void)updateTextureMapping:(id<MTLTexture>)texture mode:(const MTLSparseTextureMappingMode)mode
              indirectBuffer:(id<MTLBuffer>)indirectBuffer indirectBufferOffset:(NSUInteger)indirectBufferOffset
{
    (void)texture; (void)mode; (void)indirectBuffer; (void)indirectBufferOffset;
    [self active];
    [NSException raise:NSInvalidArgumentException format:@"Sparse texture mappings are not supported"];
}
- (void)updateTextureMapping:(id<MTLTexture>)texture mode:(const MTLSparseTextureMappingMode)mode
                      region:(const MTLRegion)region mipLevel:(const NSUInteger)mipLevel slice:(const NSUInteger)slice
{
    (void)texture; (void)mode; (void)region; (void)mipLevel; (void)slice;
    [self active];
    [NSException raise:NSInvalidArgumentException format:@"Sparse texture mappings are not supported"];
}
- (void)updateTextureMappings:(id<MTLTexture>)texture mode:(const MTLSparseTextureMappingMode)mode
                      regions:(const MTLRegion *)regions mipLevels:(const NSUInteger *)mipLevels
                       slices:(const NSUInteger *)slices numRegions:(NSUInteger)numRegions
{
    (void)texture; (void)mode; (void)regions; (void)mipLevels; (void)slices; (void)numRegions;
    [self active];
    [NSException raise:NSInvalidArgumentException format:@"Sparse texture mappings are not supported"];
}
@end

@implementation xMetalCommandBuffer (ResourceState)
- (id<MTLResourceStateCommandEncoder>)resourceStateCommandEncoder
{
    return (id)[[xMetalResourceStateCommandEncoder alloc] initWithCommandBuffer:self];
}
- (id<MTLResourceStateCommandEncoder>)resourceStateCommandEncoderWithDescriptor:(MTLResourceStatePassDescriptor *)descriptor
{
    if (!defaultPass(descriptor,[MTLResourceStatePassDescriptor resourceStatePassDescriptor])) return nil;
    return [self resourceStateCommandEncoder];
}
@end
