// SPDX-License-Identifier: BSD-2-Clause-Patent
- (void)bindTables:(const __unsafe_unretained id *)values range:(NSRange)r
              type:(MTLDataType)type stage:(MTLRenderStages)stage
{
    [self checkActive];
    if (r.location>31 || r.length>31-r.location || (r.length && !values)) {
        [_owner recordEncoderError:kIOReturnBadArgument];
        return;
    }
    for (NSUInteger i=0;i<r.length;++i) {
        if (!xMetalAcceptBinding(_device,values[i],type,stage)) {
            [_owner recordEncoderError:kIOReturnBadArgument];
            return;
        }
    }
    for (NSUInteger i=0;i<r.length;++i) {
        auto index=r.location+i;
#ifdef XMETAL_COMPUTE_TABLES
        _buffers[index]=nil;
        _offsets[index]=0;
        _inline[index]=false;
        _tables[index]=values[i];
#else
        auto &inputs=stage==MTLRenderStageVertex ? _vs : _fs;
        inputs.bind(_device,nil,0,index);
        inputs.tables[index]=values[i];
        if (stage==MTLRenderStageFragment) _levels[index]={};
#endif
    }
}

#define XMETAL_SINGLE(S,Stage,T,Kind) \
- (void)set##S##T:(id<MTL##T>)value atBufferIndex:(NSUInteger)i \
{ \
    __unsafe_unretained id v=value; \
    [self bindTables:&v range:NSMakeRange(i,1) type:MTLDataType##Kind stage:Stage]; \
}
#define XMETAL_TABLE(S,Stage,T) \
XMETAL_SINGLE(S,Stage,T,T) \
- (void)set##S##T##s:(const id<MTL##T> __unsafe_unretained *)values withBufferRange:(NSRange)r \
{ [self bindTables:values range:r type:MTLDataType##T stage:Stage]; }
#define XMETAL_TABLES(S,Stage) \
XMETAL_TABLE(S,Stage,VisibleFunctionTable) \
XMETAL_TABLE(S,Stage,IntersectionFunctionTable) \
XMETAL_SINGLE(S,Stage,AccelerationStructure,PrimitiveAccelerationStructure)
#ifdef XMETAL_COMPUTE_TABLES
XMETAL_TABLES(,MTLRenderStages(0))
#else
XMETAL_TABLES(Vertex,MTLRenderStageVertex)
XMETAL_TABLES(Fragment,MTLRenderStageFragment)
#endif
#undef XMETAL_TABLES
#undef XMETAL_TABLE
#undef XMETAL_SINGLE
