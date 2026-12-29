// SPDX-License-Identifier: BSD-2-Clause-Patent
@interface xMetalBinding : NSObject <MTLBinding>
- (instancetype)initWithField:(const air::FunctionBinding &)binding type:(MTLBindingType)type;
@end

@implementation xMetalBinding {
    NSString *_name;
    MTLBindingType _type;
    MTLBindingAccess _access;
    NSUInteger _index;
    BOOL _used;
}
- (instancetype)initWithField:(const air::FunctionBinding &)b type:(MTLBindingType)type
{
    if ((self=[super init])) {
        _name=[NSString stringWithUTF8String:b.layout.name.c_str()];
        if (!_name) return nil;
        _index=b.layout.index;
        _type=type;
        _access=b.writeOnly ? MTLBindingAccessWriteOnly :
                b.layout.writable ? MTLBindingAccessReadWrite : MTLBindingAccessReadOnly;
        _used=b.used;
    }
    return self;
}
- (NSString *)name { return _name; }
- (MTLBindingType)type { return _type; }
- (MTLBindingAccess)access { return _access; }
- (NSUInteger)index { return _index; }
- (BOOL)isUsed { return _used; }
- (BOOL)isArgument { return YES; }
@end

#define XMETAL_BINDING_FORWARDING \
- (NSString *)name { return [super name]; } \
- (MTLBindingType)type { return [super type]; } \
- (MTLBindingAccess)access { return [super access]; } \
- (NSUInteger)index { return [super index]; } \
- (BOOL)isUsed { return [super isUsed]; } \
- (BOOL)isArgument { return [super isArgument]; }

@interface xMetalTextureBinding : xMetalBinding <MTLTextureBinding>
- (instancetype)initWithField:(const air::FunctionBinding &)binding;
@end
@implementation xMetalTextureBinding {
    MTLTextureReferenceType *_texture;
    NSUInteger _count;
}
- (instancetype)initWithField:(const air::FunctionBinding &)b
{
    if ((self=[super initWithField:b type:MTLBindingTypeTexture])) {
        _texture=[[xMetalArgumentTexture alloc] initWithLayout:b.layout];
        _count=b.layout.count;
        if (!_texture || _texture.access!=self.access) return nil;
    }
    return self;
}
XMETAL_BINDING_FORWARDING
- (MTLTextureType)textureType { return _texture.textureType; }
- (MTLDataType)textureDataType { return _texture.textureDataType; }
- (BOOL)isDepthTexture { return _texture.isDepthTexture; }
- (NSUInteger)arrayLength { return _count; }
@end

@interface xMetalThreadgroupBinding : xMetalBinding <MTLThreadgroupBinding>
- (instancetype)initWithField:(const air::FunctionBinding &)binding;
@end
@implementation xMetalThreadgroupBinding
- (instancetype)initWithField:(const air::FunctionBinding &)b
{
    if ((self=[super initWithField:b type:MTLBindingTypeThreadgroupMemory])) {
        _threadgroupMemoryAlignment=b.layout.alignment;
        _threadgroupMemoryDataSize=b.layout.blockSize;
    }
    return self;
}
XMETAL_BINDING_FORWARDING
@synthesize threadgroupMemoryAlignment=_threadgroupMemoryAlignment;
@synthesize threadgroupMemoryDataSize=_threadgroupMemoryDataSize;
@end

@interface xMetalObjectPayloadBinding : xMetalBinding <MTLObjectPayloadBinding>
- (instancetype)initWithField:(const air::FunctionBinding &)binding;
@end
@implementation xMetalObjectPayloadBinding
- (instancetype)initWithField:(const air::FunctionBinding &)b
{
    if ((self=[super initWithField:b type:MTLBindingTypeObjectPayload])) {
        _objectPayloadAlignment=b.layout.alignment;
        _objectPayloadDataSize=b.layout.blockSize;
    }
    return self;
}
XMETAL_BINDING_FORWARDING
@synthesize objectPayloadAlignment=_objectPayloadAlignment;
@synthesize objectPayloadDataSize=_objectPayloadDataSize;
@end

@interface xMetalTensorAuxiliaryPlane : NSObject <MTLTensorAuxiliaryPlane>
@property(nonatomic,readonly) MTLTensorPlaneType planeType;
@property(nonatomic,readonly) MTLTensorDataType dataType;
@property(nonatomic,readonly) id<MTLBuffer> buffer;
@property(nonatomic,readonly) NSUInteger bufferOffset;
@property(nonatomic,readonly) MTLTensorExtents *blockFactors;
@end
@implementation xMetalTensorAuxiliaryPlane
@synthesize planeType=_planeType, dataType=_dataType, buffer=_buffer, bufferOffset=_bufferOffset, blockFactors=_blockFactors;
@end

@interface xMetalTensorBinding : xMetalBinding <MTLTensorBinding>
@property(nonatomic,readonly) MTLTensorDataType tensorDataType;
@property(nonatomic,readonly) MTLDataType indexType;
@property(nonatomic,readonly) MTLTensorExtents *dimensions;
@property(nonatomic,readonly) NSArray<MTLTensorAuxiliaryPlaneType *> *auxiliaryPlanes;
@end
@implementation xMetalTensorBinding
XMETAL_BINDING_FORWARDING
@synthesize tensorDataType=_tensorDataType, indexType=_indexType, dimensions=_dimensions;
- (NSArray<MTLTensorAuxiliaryPlaneType *> *)auxiliaryPlanes
{
    (void)[xMetalTensorAuxiliaryPlane class];
    return @[];
}
@end
#undef XMETAL_BINDING_FORWARDING

@interface xMetalDirectPointer : xMetalArgumentPointer
@end
@implementation xMetalDirectPointer
- (BOOL)elementIsArgumentBuffer { return NO; }
@end

@interface xMetalDirectBinding : xMetalBinding <MTLBufferBinding>
- (instancetype)initWithField:(const air::FunctionBinding &)binding types:(BOOL)types;
@end
@implementation xMetalDirectBinding
@synthesize bufferAlignment=_bufferAlignment,bufferDataSize=_bufferDataSize,bufferDataType=_bufferDataType;
@synthesize bufferPointerType=_bufferPointerType;
- (instancetype)initWithField:(const air::FunctionBinding &)b types:(BOOL)types
{
    if ((self=[super initWithField:b type:MTLBindingTypeBuffer])) {
        const auto &f=b.layout;
        _bufferAlignment=f.alignment;
        _bufferDataSize=f.blockSize;
        _bufferDataType=b.structure ? MTLDataTypeStruct : argumentScalar(f.type);
        if (types) {
            _bufferPointerType=[[xMetalDirectPointer alloc] initWithLayout:f isStruct:b.structure];
            if (!_bufferPointerType || !_bufferDataType || _bufferPointerType.elementType!=_bufferDataType ||
                _bufferPointerType.dataSize!=f.blockSize || _bufferPointerType.alignment!=f.alignment) return nil;
        }
    }
    return self;
}
- (MTLStructType *)bufferStructType { return _bufferPointerType.elementStructType; }
@end

namespace {
id<MTLBinding> bindingFor(const air::FunctionBinding &b,bool types)
{
    const auto &kind=b.layout.kind;
    if (kind=="air.texture") return [[xMetalTextureBinding alloc] initWithField:b];
    if (kind=="air.threadgroup") return [[xMetalThreadgroupBinding alloc] initWithField:b];
    if (kind=="air.payload") return [[xMetalObjectPayloadBinding alloc] initWithField:b];
    if (kind=="air.buffer") return [[xMetalDirectBinding alloc] initWithField:b types:types];
    if (kind=="air.indirect_buffer" && b.used) return [[xMetalBufferBinding alloc] initWithLayout:b.layout];
    MTLBindingType type;
    if (kind=="air.sampler") type=MTLBindingTypeSampler;
    else if (kind=="air.visible_function_table") type=MTLBindingTypeVisibleFunctionTable;
    else if (kind=="air.primitive_acceleration_structure") type=MTLBindingTypePrimitiveAccelerationStructure;
    else if (kind=="air.instance_acceleration_structure") type=MTLBindingTypeInstanceAccelerationStructure;
    else if (kind=="air.imageblock") type=MTLBindingTypeImageblock;
    else return nil;
    return [[xMetalBinding alloc] initWithField:b type:type];
}

NSArray<id<MTLBinding>> *reflectedBindings(xMetalFunction *function,MTLPipelineOption options,NSError **error)
{
    if (!function) return @[];
    const auto *variant=function.variant;
    auto result=[NSMutableArray array];
    std::string reason;
    std::vector<air::FunctionBinding> fields;
    try {
        if (function.library.catalog->reflectBindings(function.entryName.UTF8String,
                variant ? &variant->bindings : nullptr,fields,reason)) {
            for (const auto &field:fields) {
                auto binding=bindingFor(field,options&MTLPipelineOptionBufferTypeInfo);
                if (!binding) {
                    fail(error,MTLLibraryErrorUnsupported,[NSString stringWithFormat:@"Missing layout for %s",
                                                        field.layout.name.c_str()]);
                    return nil;
                }
                [result addObject:binding];
            }
            return [result copy];
        }
    } catch (const std::bad_alloc &) {
        fail(error,MTLLibraryErrorInternal,@"Could not allocate binding reflection");
        return nil;
    }
    fail(error,MTLLibraryErrorUnsupported,@(reason.c_str()));
    return nil;
}
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
@interface xMetalReflectedArgument : MTLArgument
@property(nonatomic,strong) id<MTLBinding> binding;
@end
@implementation xMetalReflectedArgument
- (NSString *)name { return _binding.name; }
- (MTLArgumentType)type { return MTLArgumentType(_binding.type); }
- (NSUInteger)index { return _binding.index; }
- (MTLBindingAccess)access { return _binding.access; }
- (BOOL)isActive { return _binding.isUsed; }
- (NSUInteger)bufferAlignment { return [(id<MTLBufferBinding>)_binding bufferAlignment]; }
- (NSUInteger)bufferDataSize { return [(id<MTLBufferBinding>)_binding bufferDataSize]; }
- (MTLDataType)bufferDataType { return [(id<MTLBufferBinding>)_binding bufferDataType]; }
- (MTLStructType *)bufferStructType { return [(id<MTLBufferBinding>)_binding bufferStructType]; }
- (MTLPointerType *)bufferPointerType { return [(id<MTLBufferBinding>)_binding bufferPointerType]; }
- (NSUInteger)threadgroupMemoryAlignment { return [(id<MTLThreadgroupBinding>)_binding threadgroupMemoryAlignment]; }
- (NSUInteger)threadgroupMemoryDataSize { return [(id<MTLThreadgroupBinding>)_binding threadgroupMemoryDataSize]; }
- (MTLTextureType)textureType { return [(id<MTLTextureBinding>)_binding textureType]; }
- (MTLDataType)textureDataType { return [(id<MTLTextureBinding>)_binding textureDataType]; }
- (BOOL)isDepthTexture { return [(id<MTLTextureBinding>)_binding isDepthTexture]; }
- (NSUInteger)arrayLength { return [(id<MTLTextureBinding>)_binding arrayLength]; }
@end

static NSArray *legacyBindings(NSArray<id<MTLBinding>> *bindings)
{
    auto result=[NSMutableArray array];
    for (id<MTLBinding> b in bindings) if (b.isArgument) {
        auto argument=[xMetalReflectedArgument new];
        argument.binding=b;
        [result addObject:argument];
    }
    return [result copy];
}

@interface xMetalComputeInfo : MTLComputePipelineReflection
@property(nonatomic,copy) NSArray<id<MTLBinding>> *entries;
@end
@implementation xMetalComputeInfo
- (NSArray *)bindings { return _entries; }
- (NSArray *)arguments { return legacyBindings(_entries); }
@end

@interface xMetalRenderInfo : MTLRenderPipelineReflection
@property(nonatomic,copy) NSArray *stages;
@end
@implementation xMetalRenderInfo
- (NSArray *)vertexBindings { return _stages[0]; }
- (NSArray *)fragmentBindings { return _stages[1]; }
- (NSArray *)tileBindings { return _stages[2]; }
- (NSArray *)objectBindings { return _stages[3]; }
- (NSArray *)meshBindings { return _stages[4]; }
- (NSArray *)vertexArguments { return legacyBindings(_stages[0]); }
- (NSArray *)fragmentArguments { return legacyBindings(_stages[1]); }
- (NSArray *)tileArguments { return legacyBindings(_stages[2]); }
@end
#pragma clang diagnostic pop

@interface xMetalFunctionReflection : MTLFunctionReflection
@property(nonatomic,copy) NSArray<id<MTLBinding>> *entries;
@end
@implementation xMetalFunctionReflection
- (NSArray *)bindings { return _entries; }
- (NSString *)userAnnotation { return nil; }
@end

MTLFunctionReflection *xMetalFunctionInfo(xMetalFunction *f)
{
    if (!f) return nil;
    auto info=[xMetalFunctionReflection new];
    info.entries=reflectedBindings(f,MTLPipelineOptionBindingInfo|MTLPipelineOptionBufferTypeInfo,nullptr);
    return info.entries ? info : nil;
}

MTLComputePipelineReflection *xMetalComputeReflection(xMetalFunction *f,MTLPipelineOption options,NSError **error)
{
    (void)[xMetalTensorBinding class];
    auto result=[xMetalComputeInfo new];
    result.entries=reflectedBindings(f,options,error);
    return result.entries ? result : nil;
}

MTLRenderPipelineReflection *xMetalRenderReflection(xMetalFunction *v,xMetalFunction *f,xMetalFunction *t,
    xMetalFunction *o,xMetalFunction *m,MTLPipelineOption options,NSError **error)
{
    auto stages=[NSMutableArray arrayWithCapacity:5];
    for (auto fn:{v,f,t,o,m}) {
        auto bindings=reflectedBindings(fn,options,error);
        if (!bindings) return nil;
        [stages addObject:bindings];
    }
    auto result=[xMetalRenderInfo new];
    result.stages=stages;
    return result;
}
