// SPDX-License-Identifier: BSD-2-Clause-Patent
- (BOOL)validTileRange:(NSRange)r capacity:(NSUInteger)n data:(const void *)ptr
{
    [self checkActive];
    if (!_sent && !_invalid && r.location<=n && r.length<=n-r.location && (!r.length || ptr)) return YES;
    [self fail];
    return NO;
}
- (void)setTileTextures:(const id<MTLTexture> __unsafe_unretained *)textures withRange:(NSRange)r
{
    if (![self validTileRange:r capacity:32 data:textures]) return;
    for (NSUInteger i=0;i<r.length;++i)
        [self setTileTexture:(xMetalTexture *)textures[i] atIndex:r.location+i];
}
- (void)setTileSamplerState:(xMetalSamplerState *)s atIndex:(NSUInteger)i
{
    [self checkActive];
    if (_sent || _invalid || i>=16 || (s && (object_getClass(s)!=xMetalSamplerState.class || s.device!=_device))) {
        [self fail];
        return;
    }
    _samplers[i]=s;
    _lod[i]={-1,0};
}
- (void)setTileSamplerState:(xMetalSamplerState *)s lodMinClamp:(float)low lodMaxClamp:(float)high atIndex:(NSUInteger)i
{
    [self setTileSamplerState:s atIndex:i];
    if (_invalid || !sm8850gpu::draw::detail::validLod(low,high)) [self fail];
    else if (s) _lod[i]={low,high};
}
- (void)setTileSamplerStates:(const id<MTLSamplerState> __unsafe_unretained *)states withRange:(NSRange)r
{
    if (![self validTileRange:r capacity:16 data:states]) return;
    for (NSUInteger i=0;i<r.length;++i)
        [self setTileSamplerState:(xMetalSamplerState *)states[i] atIndex:r.location+i];
}
- (void)setTileSamplerStates:(const id<MTLSamplerState> __unsafe_unretained *)states
               lodMinClamps:(const float *)low lodMaxClamps:(const float *)high withRange:(NSRange)r
{
    if (![self validTileRange:r capacity:16 data:low && high ? states : nullptr]) return;
    for (NSUInteger i=0;i<r.length;++i)
        [self setTileSamplerState:(xMetalSamplerState *)states[i] lodMinClamp:low[i] lodMaxClamp:high[i]
                          atIndex:r.location+i];
}
- (void)bindTileResource:(id)value type:(MTLDataType)type slot:(NSUInteger)i
{
    [self checkActive];
    if (_sent || _invalid || i>=31 || (value && !xMetalAcceptBinding(_device,value,type,MTLRenderStageTile))) {
        [self fail];
        return;
    }
    _buffers[i]={};
    _sizes[i]=0;
    _tables[i]=value;
}
- (void)setTileVisibleFunctionTable:(id<MTLVisibleFunctionTable>)value atBufferIndex:(NSUInteger)i
{
    [self bindTileResource:value type:MTLDataTypeVisibleFunctionTable slot:i];
}
- (void)setTileVisibleFunctionTables:(const id<MTLVisibleFunctionTable> __unsafe_unretained *)values
                    withBufferRange:(NSRange)r
{
    if (![self validTileRange:r capacity:31 data:values]) return;
    for (NSUInteger i=0;i<r.length;++i) [self setTileVisibleFunctionTable:values[i] atBufferIndex:r.location+i];
}
- (void)setTileIntersectionFunctionTable:(id<MTLIntersectionFunctionTable>)value atBufferIndex:(NSUInteger)i
{
    [self bindTileResource:value type:MTLDataTypeIntersectionFunctionTable slot:i];
}
- (void)setTileIntersectionFunctionTables:(const id<MTLIntersectionFunctionTable> __unsafe_unretained *)values
                         withBufferRange:(NSRange)r
{
    if (![self validTileRange:r capacity:31 data:values]) return;
    for (NSUInteger i=0;i<r.length;++i) [self setTileIntersectionFunctionTable:values[i] atBufferIndex:r.location+i];
}
- (void)setTileAccelerationStructure:(id<MTLAccelerationStructure>)value atBufferIndex:(NSUInteger)i
{
    [self bindTileResource:value type:MTLDataTypePrimitiveAccelerationStructure slot:i];
}
- (void)setThreadgroupMemoryLength:(NSUInteger)length offset:(NSUInteger)offset atIndex:(NSUInteger)i
{
    [self checkActive];
    if (_sent || _invalid || i>=31 || length || offset) [self fail];
}
- (void)useResource:(id<MTLResource>)resource usage:(MTLResourceUsage)usage stages:(MTLRenderStages)stages
{
    [self checkActive];
    if (stages!=MTLRenderStageTile || !usage || (usage&~NSUInteger(7)) || object_getClass(resource)==xMetalHeap.class)
        [self fail];
    else [_owner trackEncoderResource:resource];
}
- (void)useResource:(id<MTLResource>)resource usage:(MTLResourceUsage)usage
{
    [self useResource:resource usage:usage stages:MTLRenderStageTile];
}
- (void)useResources:(const id<MTLResource> __unsafe_unretained *)resources count:(NSUInteger)n
               usage:(MTLResourceUsage)usage stages:(MTLRenderStages)stages
{
    [self checkActive];
    if (n && !resources) { [self fail]; return; }
    for (NSUInteger i=0;i<n;++i) [self useResource:resources[i] usage:usage stages:stages];
}
- (void)useResources:(const id<MTLResource> __unsafe_unretained *)resources count:(NSUInteger)n usage:(MTLResourceUsage)usage
{
    [self useResources:resources count:n usage:usage stages:MTLRenderStageTile];
}
- (void)useHeap:(id<MTLHeap>)heap stages:(MTLRenderStages)stages
{
    [self checkActive];
    if (stages!=MTLRenderStageTile || object_getClass(heap)!=xMetalHeap.class) [self fail];
    else [_owner trackEncoderResource:heap];
}
- (void)useHeap:(id<MTLHeap>)heap
{
    [self useHeap:heap stages:MTLRenderStageTile];
}
- (void)useHeaps:(const id<MTLHeap> __unsafe_unretained *)heaps count:(NSUInteger)n stages:(MTLRenderStages)stages
{
    [self checkActive];
    if (n && !heaps) { [self fail]; return; }
    for (NSUInteger i=0;i<n;++i) [self useHeap:heaps[i] stages:stages];
}
- (void)useHeaps:(const id<MTLHeap> __unsafe_unretained *)heaps count:(NSUInteger)n
{
    [self useHeaps:heaps count:n stages:MTLRenderStageTile];
}
