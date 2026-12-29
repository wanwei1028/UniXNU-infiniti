// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "FunctionTables.h"
#import "../xMetalRender.h"
#import "../xMetalResourceID.h"

namespace {
char fragmentSymbols, vertexSymbols;
char linkRecipe;
// Only opt-in pipelines capture a recipe. Rebuilding produces a new immutable
// PSO with its own symbol identities and variant cache.
static id appendVisible(id pipeline,NSArray *functions,bool binary,NSError **error,NSArray *vertices=nil);
bool otherDefinitions(id list)
{
    return list && (![list isKindOfClass:NSArray.class] || [(NSArray *)list count]);
}
void tableCheck(bool valid)
{
    if (!valid) [NSException raise:NSInvalidArgumentException format:@"Invalid function table binding"];
}
void tableRange(NSRange r,NSUInteger count)
{
    tableCheck(r.location<=count && r.length<=count-r.location);
}
}

@interface xMetalFunctionHandle : NSObject <MTLFunctionHandle>
@property(nonatomic,strong) xMetalFunction *definition;
@property(nonatomic) NSUInteger ordinal;
@end
@implementation xMetalFunctionHandle
- (id<MTLDevice>)device { return (id)_definition.device; }
- (MTLFunctionType)functionType { return _definition.functionType; }
- (NSString *)name { return _definition.name; }
- (MTLResourceID)gpuResourceID { return xMetalIDForResource(_definition.device,self); }
@end

@interface xMetal4BinaryFunction : NSObject <MTL4BinaryFunction>
@property(nonatomic,readonly) xMetalFunction *definition;
@property(nonatomic,readonly) NSData *input;
@property(nonatomic,readonly) NSString *name;
- (instancetype)initWithFunction:(xMetalFunction *)function name:(NSString *)name input:(NSData *)data;
@end
static bool linkedBinary4(xMetal4BinaryFunction *binary,xMetalFunction *definition);
@implementation xMetal4BinaryFunction
- (instancetype)initWithFunction:(xMetalFunction *)function name:(NSString *)name input:(NSData *)data
{
    if (!function || !data.length || !(self=[super init])) return nil;
    _definition=function;
    _input=[data copy];
    _name=[name copy];
    return self;
}
- (MTLFunctionType)functionType { return _definition.functionType; }
@end

@interface xMetalFunction (VisibleFunctionOwner)
@property(nonatomic,readonly) xMetalLibrary *library;
@end

static void exportFunctions(id pipeline,NSArray *functions,const void *key)
{
    if (!functions.count) return;
    auto symbols=[NSMutableDictionary dictionaryWithCapacity:functions.count];
    for (xMetalFunction *f in functions) {
        // A preloaded definition resolves an external call. It has no
        // visible table ordinal and the AIR linker assigns it none.
        if (f.library.type==MTLLibraryTypeDynamic) continue;
        auto handle=[xMetalFunctionHandle new];
        handle.definition=f;
        handle.ordinal=symbols.count+1;
        symbols[f.name]=handle;
    }
    objc_setAssociatedObject(pipeline,key,[symbols copy],OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

void xMetalExportFragmentFunctions(id pipeline,NSArray *functions)
{
    exportFunctions(pipeline,functions,&fragmentSymbols);
}

void xMetalExportVertexFunctions(id pipeline,NSArray *functions)
{
    exportFunctions(pipeline,functions,&vertexSymbols);
}

@interface xMetalAllocation : NSObject <MTLAllocation> {
@protected
    xMetalBuffer *_storage;
}
- (instancetype)initWithStorage:(xMetalBuffer *)storage;
@end
@implementation xMetalAllocation
- (instancetype)initWithStorage:(xMetalBuffer *)storage
{
    if (!storage || !(self=[super init])) return nil;
    _storage=storage;
    return self;
}
- (NSUInteger)allocatedSize { return _storage.allocatedSize; }
@end

@interface xMetalResource : xMetalAllocation <MTLResource>
- (xmetal::driver::Buffer *)backing;
@end
@implementation xMetalResource
@synthesize label=_label;
- (NSUInteger)allocatedSize { return [super allocatedSize]; }
- (xmetal::driver::Buffer *)backing { return _storage.backing; }
- (id<MTLDevice>)device { return (id)_storage.device; }
- (MTLCPUCacheMode)cpuCacheMode { return _storage.cpuCacheMode; }
- (MTLStorageMode)storageMode { return _storage.storageMode; }
- (MTLResourceOptions)resourceOptions { return _storage.resourceOptions; }
- (MTLHazardTrackingMode)hazardTrackingMode { return _storage.hazardTrackingMode; }
- (id<MTLHeap>)heap { return (id)_storage.heap; }
- (NSUInteger)heapOffset { return _storage.heapOffset; }
- (BOOL)isAliasable { return _storage.isAliasable; }
- (void)makeAliasable { [(id<MTLResource>)_storage makeAliasable]; }
- (kern_return_t)setOwnerWithIdentity:(task_id_token_t)token
{
    return [_storage respondsToSelector:_cmd] ? [(id<MTLResource>)_storage setOwnerWithIdentity:token] : KERN_NOT_SUPPORTED;
}
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state
{
    return [_storage respondsToSelector:_cmd] ? [(id<MTLResource>)_storage setPurgeableState:state] : MTLPurgeableStateNonVolatile;
}
@end

@interface xMetalFunctionTable : xMetalResource
- (xMetalBuffer *)dispatchBuffer;
@property(nonatomic,readonly) MTLRenderStages stage;
@property(nonatomic,readonly) id pipeline;
- (instancetype)initWithPipeline:(id)pipeline stage:(MTLRenderStages)stage count:(NSUInteger)count;
- (void)bindHandles:(const id<MTLFunctionHandle> __unsafe_unretained *)values range:(NSRange)range
                type:(MTLFunctionType)type;
- (void)fill:(NSRange)range signature:(MTLIntersectionFunctionSignature)signature curve:(bool)curve;
@end

@implementation xMetalFunctionTable {
    NSMutableDictionary<NSNumber *,xMetalFunctionHandle *> *_functions;
}
- (instancetype)initWithPipeline:(id)pipeline stage:(MTLRenderStages)stage count:(NSUInteger)count
{
    auto device=(xMetalDevice *)[(id<MTLComputePipelineState>)pipeline device];
    if (!count || count>device.maxBufferLength/sizeof(uint64_t) || count>UINT32_MAX/sizeof(uint64_t)) return nil;
    auto storage=[device newBufferWithLength:count*sizeof(uint64_t) options:MTLResourceStorageModeShared];
    if (!storage.contents || !(self=[super initWithStorage:storage])) return nil;
    memset(storage.contents,0,storage.length);
    _stage=stage;
    _pipeline=pipeline;
    _functions=[NSMutableDictionary dictionary];
    return self;
}
- (xMetalBuffer *)dispatchBuffer { return _storage; }
- (void)bindHandles:(const id<MTLFunctionHandle> __unsafe_unretained *)values range:(NSRange)range
                type:(MTLFunctionType)type
{
    tableRange(range,_storage.length/sizeof(uint64_t));
    tableCheck(values || !range.length);
    NSDictionary *symbols=nil;
    if (!_stage || _stage==MTLRenderStageFragment) symbols=objc_getAssociatedObject(_pipeline,&fragmentSymbols);
    else if (_stage==MTLRenderStageVertex) symbols=objc_getAssociatedObject(_pipeline,&vertexSymbols);
    for (NSUInteger i=0;i<range.length;++i) {
        auto f=values[i];
        tableCheck(!f || (object_getClass(f)==xMetalFunctionHandle.class && f.functionType==type && symbols[f.name]==f));
    }
    @synchronized (self) {
        for (NSUInteger i=0;i<range.length;++i) {
            auto slot=range.location+i;
            auto f=values[i];
            _functions[@(slot)]=(xMetalFunctionHandle *)f;
            // Runtime shader targets are one-based, in the original link order.
            static_cast<uint64_t *>(_storage.contents)[slot]=type==MTLFunctionTypeVisible ?
                [(xMetalFunctionHandle *)f ordinal] : (f ? f.gpuResourceID._impl : 0);
        }
    }
}
- (void)fill:(NSRange)range signature:(MTLIntersectionFunctionSignature)signature curve:(bool)curve
{
    tableRange(range,_storage.length/sizeof(uint64_t));
    tableCheck(!(signature&~NSUInteger(1023)));
    const uint64_t code=(uint64_t(curve?2:1)<<62)|signature;
    @synchronized (self) {
        for (NSUInteger i=range.location;i<NSMaxRange(range);++i) {
            [_functions removeObjectForKey:@(i)];
            static_cast<uint64_t *>(_storage.contents)[i]=code;
        }
    }
}
@end

#define XMETAL_RESOURCE_FORWARDING \
- (NSUInteger)allocatedSize { return [super allocatedSize]; } \
- (id<MTLDevice>)device { return [super device]; } \
- (MTLCPUCacheMode)cpuCacheMode { return [super cpuCacheMode]; } \
- (MTLStorageMode)storageMode { return [super storageMode]; } \
- (MTLResourceOptions)resourceOptions { return [super resourceOptions]; } \
- (MTLHazardTrackingMode)hazardTrackingMode { return [super hazardTrackingMode]; } \
- (id<MTLHeap>)heap { return [super heap]; } \
- (NSUInteger)heapOffset { return [super heapOffset]; } \
- (BOOL)isAliasable { return [super isAliasable]; } \
- (void)makeAliasable { [super makeAliasable]; } \
- (kern_return_t)setOwnerWithIdentity:(task_id_token_t)token { return [super setOwnerWithIdentity:token]; } \
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state { return [super setPurgeableState:state]; } \
_Pragma("clang diagnostic push") \
_Pragma("clang diagnostic ignored \"-Wunused-property-ivar\"") \
- (NSString *)label { return [super label]; } \
- (void)setLabel:(NSString *)label { [super setLabel:label]; } \
_Pragma("clang diagnostic pop")

#define XMETAL_FUNCTION_SLOTS(Kind) \
- (MTLResourceID)gpuResourceID { return xMetalIDForResource(_storage.device,self); } \
- (void)setFunction:(id<MTLFunctionHandle>)f atIndex:(NSUInteger)i \
{ \
    __unsafe_unretained id<MTLFunctionHandle> entry=f; \
    [self bindHandles:&entry range:NSMakeRange(i,1) type:MTLFunctionType##Kind]; \
} \
- (void)setFunctions:(const id<MTLFunctionHandle> __unsafe_unretained *)values withRange:(NSRange)r \
{ [self bindHandles:values range:r type:MTLFunctionType##Kind]; }

@interface xMetalVisibleFunctionTable : xMetalFunctionTable <MTLVisibleFunctionTable>
@end
@implementation xMetalVisibleFunctionTable
XMETAL_RESOURCE_FORWARDING
XMETAL_FUNCTION_SLOTS(Visible)
@end

@interface xMetalIntersectionFunctionTable : xMetalFunctionTable <MTLIntersectionFunctionTable>
@end
@implementation xMetalIntersectionFunctionTable {
    id _arguments[31];
    NSUInteger _offsets[31];
}
XMETAL_RESOURCE_FORWARDING
XMETAL_FUNCTION_SLOTS(Intersection)
- (void)setOpaqueTriangleIntersectionFunctionWithSignature:(MTLIntersectionFunctionSignature)s atIndex:(NSUInteger)i
{ [self fill:NSMakeRange(i,1) signature:s curve:false]; }
- (void)setOpaqueTriangleIntersectionFunctionWithSignature:(MTLIntersectionFunctionSignature)s withRange:(NSRange)r
{ [self fill:r signature:s curve:false]; }
- (void)setOpaqueCurveIntersectionFunctionWithSignature:(MTLIntersectionFunctionSignature)s atIndex:(NSUInteger)i
{ [self fill:NSMakeRange(i,1) signature:s curve:true]; }
- (void)setOpaqueCurveIntersectionFunctionWithSignature:(MTLIntersectionFunctionSignature)s withRange:(NSRange)r
{ [self fill:r signature:s curve:true]; }
- (void)setBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)i
{
    __unsafe_unretained id<MTLBuffer> b=buffer;
    [self setBuffers:&b offsets:&offset withRange:NSMakeRange(i,1)];
}
- (void)setBuffers:(const id<MTLBuffer> __unsafe_unretained *)buffers offsets:(const NSUInteger *)offsets
         withRange:(NSRange)r
{
    tableRange(r,31);
    tableCheck(!r.length || (buffers && offsets));
    for (NSUInteger i=0;i<r.length;++i) {
        auto b=buffers[i];
        tableCheck(b ? object_getClass(b)==xMetalBuffer.class && b.device==self.device && offsets[i]<b.length
                     : !offsets[i]);
    }
    @synchronized (self) {
        for (NSUInteger i=0;i<r.length;++i) {
            _arguments[r.location+i]=buffers[i];
            _offsets[r.location+i]=offsets[i];
        }
    }
}
- (void)setVisibleFunctionTable:(id<MTLVisibleFunctionTable>)value atBufferIndex:(NSUInteger)i
{
    __unsafe_unretained id<MTLVisibleFunctionTable> table=value;
    [self setVisibleFunctionTables:&table withBufferRange:NSMakeRange(i,1)];
}
- (void)setVisibleFunctionTables:(const id<MTLVisibleFunctionTable> __unsafe_unretained *)tables
                 withBufferRange:(NSRange)r
{
    tableRange(r,31);
    tableCheck(!r.length || tables);
    for (NSUInteger i=0;i<r.length;++i) {
        auto t=(xMetalVisibleFunctionTable *)tables[i];
        tableCheck(!t || (object_getClass(t)==xMetalVisibleFunctionTable.class &&
                   t.pipeline==self.pipeline && t.stage==self.stage));
    }
    @synchronized (self) {
        for (NSUInteger i=0;i<r.length;++i) {
            _arguments[r.location+i]=tables[i];
            _offsets[r.location+i]=0;
        }
    }
}
@end
#undef XMETAL_RESOURCE_FORWARDING
#undef XMETAL_FUNCTION_SLOTS

xMetalBuffer *xMetalVisibleTableBuffer(id value,id pipeline,MTLRenderStages stage)
{
    auto table=(xMetalVisibleFunctionTable *)value;
    if (object_getClass(table)!=xMetalVisibleFunctionTable.class || !pipeline ||
        table.pipeline!=pipeline || table.stage!=stage) return nil;
    return [table dispatchBuffer];
}

bool xMetalTableResource(id value)
{
    const auto c=object_getClass(value);
    return c==xMetalAccelerationStructure.class || c==xMetalVisibleFunctionTable.class ||
           c==xMetalIntersectionFunctionTable.class;
}

bool xMetalAcceptBinding(xMetalDevice *device,id value,MTLDataType type,MTLRenderStages stage)
{
    if (!value) return true;
    auto c=object_getClass(value);
    if (type==MTLDataTypePrimitiveAccelerationStructure)
        return c==xMetalAccelerationStructure.class && [(id<MTLResource>)value device]==(id)device;
    return ((type==MTLDataTypeVisibleFunctionTable && c==xMetalVisibleFunctionTable.class) ||
            (type==MTLDataTypeIntersectionFunctionTable && c==xMetalIntersectionFunctionTable.class)) &&
           [(xMetalFunctionTable *)value stage]==stage && [(id<MTLResource>)value device]==(id)device;
}

@implementation xMetalRenderPipelineState (FunctionTables)
- (id<MTLFunctionHandle>)functionHandleWithName:(NSString *)name stage:(MTLRenderStages)stage
{
    if (!name || (stage!=MTLRenderStageFragment && stage!=MTLRenderStageVertex)) return nil;
    NSDictionary *symbols=objc_getAssociatedObject(self,stage==MTLRenderStageVertex ? &vertexSymbols : &fragmentSymbols);
    return symbols[name];
}
- (id<MTLFunctionHandle>)functionHandleWithFunction:(id<MTLFunction>)function stage:(MTLRenderStages)stage
{
    if (object_getClass(function)!=xMetalFunction.class) return nil;
    auto handle=(xMetalFunctionHandle *)[self functionHandleWithName:function.name stage:stage];
    return handle.definition==(id)function ? handle : nil;
}
- (id<MTLFunctionHandle>)functionHandleWithBinaryFunction:(id<MTL4BinaryFunction>)function stage:(MTLRenderStages)stage
{
    if (object_getClass(function)!=xMetal4BinaryFunction.class) return nil;
    auto binary=(xMetal4BinaryFunction *)function;
    auto handle=(xMetalFunctionHandle *)[self functionHandleWithName:binary.definition.name stage:stage];
    return linkedBinary4(binary,handle.definition) ? handle : nil;
}
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithAdditionalBinaryFunctions:(MTLRenderPipelineFunctionsDescriptor *)additionalBinaryFunctions
                                                                            error:(NSError **)error
{
    auto d=additionalBinaryFunctions;
    if (![d isKindOfClass:MTLRenderPipelineFunctionsDescriptor.class] ||
        otherDefinitions(d.tileAdditionalBinaryFunctions))
        return appendVisible(self,nil,true,error);
    return appendVisible(self,d.fragmentAdditionalBinaryFunctions,false,error,d.vertexAdditionalBinaryFunctions);
}
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithBinaryFunctions:(MTL4RenderPipelineBinaryFunctionsDescriptor *)additionalBinaryFunctions
                                                                  error:(NSError **)error
{
    auto d=additionalBinaryFunctions;
    if (![d isKindOfClass:MTL4RenderPipelineBinaryFunctionsDescriptor.class] ||
        otherDefinitions(d.tileAdditionalBinaryFunctions) ||
        otherDefinitions(d.objectAdditionalBinaryFunctions) || otherDefinitions(d.meshAdditionalBinaryFunctions))
        return appendVisible(self,nil,true,error);
    return appendVisible(self,d.fragmentAdditionalBinaryFunctions,true,error,d.vertexAdditionalBinaryFunctions);
}
- (id<MTLVisibleFunctionTable>)newVisibleFunctionTableWithDescriptor:(MTLVisibleFunctionTableDescriptor *)d
                                                              stage:(MTLRenderStages)s
{
    if (s!=MTLRenderStageVertex && s!=MTLRenderStageFragment && s!=MTLRenderStageTile) return nil;
    return [[xMetalVisibleFunctionTable alloc] initWithPipeline:self stage:s count:d.functionCount];
}
- (id<MTLIntersectionFunctionTable>)newIntersectionFunctionTableWithDescriptor:(MTLIntersectionFunctionTableDescriptor *)d
                                                                        stage:(MTLRenderStages)s
{
    if (s!=MTLRenderStageVertex && s!=MTLRenderStageFragment && s!=MTLRenderStageTile) return nil;
    return [[xMetalIntersectionFunctionTable alloc] initWithPipeline:self stage:s count:d.functionCount];
}
@end

@implementation xMetalComputePipelineState (FunctionTables)
- (id<MTLFunctionHandle>)functionHandleWithName:(NSString *)name
{
    if (!name) return nil;
    NSDictionary *symbols=objc_getAssociatedObject(self,&fragmentSymbols);
    return symbols[name];
}
- (id<MTLFunctionHandle>)functionHandleWithFunction:(id<MTLFunction>)function
{
    if (object_getClass(function)!=xMetalFunction.class) return nil;
    auto handle=(xMetalFunctionHandle *)[self functionHandleWithName:function.name];
    return handle.definition==(id)function ? handle : nil;
}
- (id<MTLFunctionHandle>)functionHandleWithBinaryFunction:(id<MTL4BinaryFunction>)function
{
    if (object_getClass(function)!=xMetal4BinaryFunction.class) return nil;
    auto binary=(xMetal4BinaryFunction *)function;
    auto handle=(xMetalFunctionHandle *)[self functionHandleWithName:binary.definition.name];
    return linkedBinary4(binary,handle.definition) ? handle : nil;
}
- (id<MTLComputePipelineState>)newComputePipelineStateWithAdditionalBinaryFunctions:(NSArray<id<MTLFunction>> *)functions
                                                                              error:(NSError **)error
{
    return appendVisible(self,functions,false,error);
}
- (id<MTLComputePipelineState>)newComputePipelineStateWithBinaryFunctions:(NSArray<id<MTL4BinaryFunction>> *)functions
                                                                    error:(NSError **)error
{
    return appendVisible(self,functions,true,error);
}
- (id<MTLVisibleFunctionTable>)newVisibleFunctionTableWithDescriptor:(MTLVisibleFunctionTableDescriptor *)d
{
    return [[xMetalVisibleFunctionTable alloc] initWithPipeline:self stage:MTLRenderStages(0) count:d.functionCount];
}
- (id<MTLIntersectionFunctionTable>)newIntersectionFunctionTableWithDescriptor:(MTLIntersectionFunctionTableDescriptor *)d
{
    return [[xMetalIntersectionFunctionTable alloc] initWithPipeline:self stage:MTLRenderStages(0) count:d.functionCount];
}
@end

@implementation xMetalDevice (FunctionHandles)
- (id<MTLFunctionHandle>)functionHandleWithFunction:(id<MTLFunction>)function
{
    if (object_getClass(function)!=xMetalFunction.class || function.device!=(id)self) return nil;
    auto f=(xMetalFunction *)function;
    if (f.functionType!=MTLFunctionTypeVisible && f.functionType!=MTLFunctionTypeIntersection) return nil;
    auto handle=[xMetalFunctionHandle new];
    handle.definition=f;
    return handle;
}
- (id<MTLFunctionHandle>)functionHandleWithBinaryFunction:(id<MTL4BinaryFunction>)function
{
    if (object_getClass(function)!=xMetal4BinaryFunction.class) return nil;
    auto binary=(xMetal4BinaryFunction *)function;
    if (!linkedBinary4(binary,binary.definition)) return nil;
    return [self functionHandleWithFunction:(id)binary.definition];
}
@end
