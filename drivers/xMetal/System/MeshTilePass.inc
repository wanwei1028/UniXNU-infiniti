// SPDX-License-Identifier: BSD-2-Clause-Patent
- (BOOL)hasTileInput
{
    return !_childWork && _scope && _scope->colors.mask==1 && _scope->pass.count==1 &&
           !_pass.resolveTexture && !_scope->pass.area.width &&
           (_pass.tileSide ?
            [xMetalTileCommandEncoder acceptsColorTexture:_targets[0] device:_device tileSide:_pass.tileSide] :
            [xMetalTileCommandEncoder acceptsColorTexture:_targets[0] device:_device]);
}
- (MTLRenderStages)renderFenceStages
{
    // The mesh/object expansion and its vertex consumer share the render
    // encoder's fence point. Waiting for the whole encoder covers both.
    MTLRenderStages stages=MTLRenderStageVertex|MTLRenderStageFragment|MTLRenderStageObject|MTLRenderStageMesh;
    if ([self hasTileInput]) stages|=MTLRenderStageTile;
    return stages;
}
- (NSUInteger)tileWidth
{
    if (_pass.imageblockSampleLength) return _pass.tileSide ?: air::TileLayout::side;
    return [self hasTileInput] ? (_pass.tileSide ?: air::TileLayout::side) : 0;
}
- (NSUInteger)tileHeight { return self.tileWidth; }
- (id<MTLRenderCommandEncoder>)tileBindings
{
    [self checkActive];
    if (!_tiles && [self hasTileInput])
        _tiles=[[xMetalTileCommandEncoder alloc] initWithinRenderPass:_owner colorTexture:_targets[0]
                                                            tileSide:self.tileWidth];
    if (!_tiles) [_owner recordEncoderError:kIOReturnUnsupported];
    return (id)_tiles;
}
- (void)setTileBytes:(const void *)bytes length:(NSUInteger)n atIndex:(NSUInteger)i
{
    [[self tileBindings] setTileBytes:bytes length:n atIndex:i];
}
- (void)setTileBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)i
{
    [[self tileBindings] setTileBuffer:buffer offset:offset atIndex:i];
}
- (void)setTileBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)i
{
    [[self tileBindings] setTileBufferOffset:offset atIndex:i];
}
- (void)setTileBuffers:(const id<MTLBuffer> __unsafe_unretained *)buffers
               offsets:(const NSUInteger *)offsets withRange:(NSRange)r
{
    [[self tileBindings] setTileBuffers:buffers offsets:offsets withRange:r];
}
- (void)setTileTexture:(id<MTLTexture>)texture atIndex:(NSUInteger)i
{
    [[self tileBindings] setTileTexture:texture atIndex:i];
}
- (void)setTileTextures:(const id<MTLTexture> __unsafe_unretained *)textures withRange:(NSRange)r
{
    [[self tileBindings] setTileTextures:textures withRange:r];
}
- (void)setTileSamplerState:(id<MTLSamplerState>)sampler atIndex:(NSUInteger)i
{
    [[self tileBindings] setTileSamplerState:sampler atIndex:i];
}
- (void)setTileSamplerStates:(const id<MTLSamplerState> __unsafe_unretained *)states withRange:(NSRange)r
{
    [[self tileBindings] setTileSamplerStates:states withRange:r];
}
- (void)setTileSamplerState:(id<MTLSamplerState>)s lodMinClamp:(float)low lodMaxClamp:(float)high atIndex:(NSUInteger)i
{
    [[self tileBindings] setTileSamplerState:s lodMinClamp:low lodMaxClamp:high atIndex:i];
}
- (void)setTileSamplerStates:(const id<MTLSamplerState> __unsafe_unretained *)states
               lodMinClamps:(const float *)low lodMaxClamps:(const float *)high withRange:(NSRange)r
{
    [[self tileBindings] setTileSamplerStates:states lodMinClamps:low lodMaxClamps:high withRange:r];
}
- (void)setTileVisibleFunctionTable:(id<MTLVisibleFunctionTable>)value atBufferIndex:(NSUInteger)i
{
    [[self tileBindings] setTileVisibleFunctionTable:value atBufferIndex:i];
}
- (void)setTileVisibleFunctionTables:(const id<MTLVisibleFunctionTable> __unsafe_unretained *)values
                    withBufferRange:(NSRange)r
{
    [[self tileBindings] setTileVisibleFunctionTables:values withBufferRange:r];
}
- (void)setTileIntersectionFunctionTable:(id<MTLIntersectionFunctionTable>)value atBufferIndex:(NSUInteger)i
{
    [[self tileBindings] setTileIntersectionFunctionTable:value atBufferIndex:i];
}
- (void)setTileIntersectionFunctionTables:(const id<MTLIntersectionFunctionTable> __unsafe_unretained *)values
                         withBufferRange:(NSRange)r
{
    [[self tileBindings] setTileIntersectionFunctionTables:values withBufferRange:r];
}
- (void)setTileAccelerationStructure:(id<MTLAccelerationStructure>)value atBufferIndex:(NSUInteger)i
{
    [[self tileBindings] setTileAccelerationStructure:value atBufferIndex:i];
}
- (void)setThreadgroupMemoryLength:(NSUInteger)length offset:(NSUInteger)offset atIndex:(NSUInteger)i
{
    [[self tileBindings] setThreadgroupMemoryLength:length offset:offset atIndex:i];
}
- (void)dispatchThreadsPerTile:(MTLSize)threads
{
    [self checkActive];
    if (!_tiles || _state || _indirectOnly || _pass.loadAction==MTLLoadActionDontCare) {
        [_owner recordEncoderError:kIOReturnUnsupported];
        return;
    }
    // Materialize the preceding attachment once. Rasterization after the tile must reload it.
    if (!_hasDraw && _pass.loadAction==MTLLoadActionClear)
        [self appendDraw:[[xMetalClearOperation alloc] initWithTarget:_targets[0] secondary:nil scope:_scope]];
    if (![self resumeAfterBarrier]) {
        [_owner recordEncoderError:kIOReturnUnsupported];
        return;
    }
    [_tiles dispatchThreadsPerTile:threads];
    [_owner recordWork:[xMetalRenderBarrier new] error:kIOReturnSuccess];
    _hasDraw=false;
}
