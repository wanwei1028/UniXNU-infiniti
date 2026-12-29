// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <map>

namespace {
struct ArgumentFormat {
    NSUInteger size=0, align=0;
    bool resource=false;
};

ArgumentFormat argumentFormat(MTLDataType t)
{
    for (auto base:{MTLDataTypeFloat2x2,MTLDataTypeHalf2x2}) {
        const NSUInteger i=NSUInteger(t)-base;
        if (i<9) {
            const NSUInteger column=(base==MTLDataTypeFloat2x2 ? 4 : 2)*(i%3 ? 4 : 2);
            return {column*(2+i/3),column};
        }
    }
    for (auto base:{MTLDataTypeFloat,MTLDataTypeHalf,MTLDataTypeInt,MTLDataTypeUInt,MTLDataTypeShort,
                    MTLDataTypeUShort,MTLDataTypeChar,MTLDataTypeUChar,MTLDataTypeBool,MTLDataTypeLong,
                    MTLDataTypeULong,MTLDataTypeBFloat}) {
        const NSUInteger i=NSUInteger(t)-base;
        if (i>=4) continue;
        const NSUInteger scalar=base==MTLDataTypeLong || base==MTLDataTypeULong ? 8 :
            base==MTLDataTypeHalf || base==MTLDataTypeShort || base==MTLDataTypeUShort || base==MTLDataTypeBFloat ? 2 :
            base==MTLDataTypeChar || base==MTLDataTypeUChar || base==MTLDataTypeBool ? 1 : 4;
        const auto bytes=scalar*(i==2 ? 4 : i+1);
        return {bytes,bytes};
    }
    switch (t) {
    case MTLDataTypePointer: case MTLDataTypeTexture: case MTLDataTypeSampler:
    case MTLDataTypeRenderPipeline: case MTLDataTypeComputePipeline: case MTLDataTypeIndirectCommandBuffer:
    case MTLDataTypeDepthStencilState: case MTLDataTypeVisibleFunctionTable:
    case MTLDataTypeIntersectionFunctionTable: case MTLDataTypePrimitiveAccelerationStructure:
    case MTLDataTypeInstanceAccelerationStructure: return {8,8,true};
    default: return {};
    }
}

MTLDataType argumentScalar(const std::string &type)
{
    struct Scalar { const char *name; MTLDataType base; };
    static constexpr Scalar types[]={{"float",MTLDataTypeFloat},{"half",MTLDataTypeHalf},{"int",MTLDataTypeInt},
        {"uint",MTLDataTypeUInt},{"short",MTLDataTypeShort},{"ushort",MTLDataTypeUShort},{"char",MTLDataTypeChar},
        {"uchar",MTLDataTypeUChar},{"bool",MTLDataTypeBool},{"long",MTLDataTypeLong},{"ulong",MTLDataTypeULong},
        {"bfloat",MTLDataTypeBFloat}};
    for (auto s:types) {
        size_t n=strlen(s.name);
        if (type.compare(0,n,s.name)) continue;
        if (type.size()==n) return s.base;
        if (type[n]<'2' || type[n]>'4') break;
        if (type.size()==n+1) return MTLDataType(s.base+type[n]-'1');
        if (type.size()==n+3 && type[n+1]=='x' && type[n+2]>='2' && type[n+2]<='4' &&
            (s.base==MTLDataTypeFloat || s.base==MTLDataTypeHalf))
            return MTLDataType(s.base+4+3*(type[n]-'2')+type[n+2]-'2');
    }
    return MTLDataTypeNone;
}

MTLDataType argumentType(const air::ArgumentField &f)
{
    if (f.kind=="air.buffer" || f.kind=="air.indirect_buffer") return MTLDataTypePointer;
    if (f.kind=="air.sampler") return MTLDataTypeSampler;
    if (f.kind=="air.texture") return MTLDataTypeTexture;
    if (f.kind=="air.indirect_constant") return argumentScalar(f.type);
    return MTLDataTypeNone;
}

void argumentCheck(bool valid)
{
    if (!valid) [NSException raise:NSInvalidArgumentException format:@"Invalid Metal argument binding"];
}
}

@interface xMetalArgumentStruct : MTLStructType
- (instancetype)initWithLayout:(const air::ArgumentField &)field;
@end

@interface xMetalArgumentPointer : MTLPointerType
- (instancetype)initWithLayout:(const air::ArgumentField &)field;
- (instancetype)initWithLayout:(const air::ArgumentField &)field isStruct:(BOOL)isStruct;
@end
@implementation xMetalArgumentPointer {
    MTLStructType *_nested;
    MTLDataType _element;
    NSUInteger _bytes, _align;
    MTLBindingAccess _access;
}
- (instancetype)initWithLayout:(const air::ArgumentField &)f
{
    return [self initWithLayout:f isStruct:NO];
}
- (instancetype)initWithLayout:(const air::ArgumentField &)f isStruct:(BOOL)isStruct
{
    if ((self=[super init])) {
        _element=argumentScalar(f.type);
        _bytes=argumentFormat(_element).size;
        _align=argumentFormat(_element).align;
        _access=f.writable ? MTLBindingAccessReadWrite : MTLBindingAccessReadOnly;
        if (isStruct || f.kind=="air.struct" || !f.members.empty()) {
            _nested=[[xMetalArgumentStruct alloc] initWithLayout:f];
            if (!_nested) return nil;
            _bytes=f.blockSize;
            _align=f.alignment;
            _element=MTLDataTypeStruct;
        }
    }
    return self;
}
- (MTLDataType)dataType { return MTLDataTypePointer; }
- (MTLDataType)elementType { return _element; }
- (MTLBindingAccess)access { return _access; }
- (NSUInteger)dataSize { return _bytes; }
- (NSUInteger)alignment { return _align; }
- (BOOL)elementIsArgumentBuffer { return !!_nested; }
- (MTLStructType *)elementStructType { return _nested; }
@end

@interface xMetalArgumentTexture : MTLTextureReferenceType
- (instancetype)initWithLayout:(const air::ArgumentField &)field;
@end
@implementation xMetalArgumentTexture {
    MTLTextureType _type;
    MTLDataType _scalar;
    MTLBindingAccess _access;
    BOOL _depth;
}
- (instancetype)initWithLayout:(const air::ArgumentField &)f
{
    if (!(self=[super init])) return nil;
    std::string type=f.type;
    if (type.compare(0,6,"array<")==0) type.erase(0,6);
    const auto open=type.find('<'), end=type.find('>');
    if (open==std::string::npos || end==std::string::npos || open>=end) return nil;
    const auto name=type.substr(0,open);
    _depth=name.compare(0,5,"depth")==0;
    if (!_depth && name.compare(0,7,"texture")) return nil;
    const auto dimension=name.substr(_depth ? 5 : 7);
    if (dimension=="1d") _type=MTLTextureType1D;
    else if (dimension=="1d_array") _type=MTLTextureType1DArray;
    else if (dimension=="2d") _type=MTLTextureType2D;
    else if (dimension=="2d_array") _type=MTLTextureType2DArray;
    else if (dimension=="2d_ms") _type=MTLTextureType2DMultisample;
    else if (dimension=="2d_ms_array") _type=MTLTextureType2DMultisampleArray;
    else if (dimension=="3d") _type=MTLTextureType3D;
    else if (dimension=="cube") _type=MTLTextureTypeCube;
    else if (dimension=="cube_array") _type=MTLTextureTypeCubeArray;
    else if (dimension=="_buffer") _type=MTLTextureTypeTextureBuffer;
    else return nil;
    const auto split=std::min(end,type.find(',',open));
    _scalar=argumentScalar(type.substr(open+1,split-open-1));
    if (!_scalar) return nil;
    _access=f.writable ? (type.find(", write>")!=std::string::npos ? MTLBindingAccessWriteOnly :
                          MTLBindingAccessReadWrite) : MTLBindingAccessReadOnly;
    return self;
}
- (MTLDataType)dataType { return MTLDataTypeTexture; }
- (MTLDataType)textureDataType { return _scalar; }
- (MTLTextureType)textureType { return _type; }
- (MTLBindingAccess)access { return _access; }
- (BOOL)isDepthTexture { return _depth; }
@end

@interface xMetalArgumentArray : MTLArrayType
- (instancetype)initWithLayout:(const air::ArgumentField &)field;
@end
@implementation xMetalArgumentArray {
    NSUInteger _length,_stride;
    MTLDataType _element;
    MTLPointerType *_pointer;
    MTLTextureReferenceType *_texture;
    MTLStructType *_struct;
}
- (instancetype)initWithLayout:(const air::ArgumentField &)f
{
    if ((self=[super init])) {
        _length=f.count;
        if (f.kind=="air.struct") {
            _element=MTLDataTypeStruct;
            _stride=f.count ? (f.size ? f.size/f.count : f.blockSize) : 0;
            _struct=[[xMetalArgumentStruct alloc] initWithLayout:f];
            if (!_struct) return nil;
            return self;
        }
        _element=argumentType(f);
        _stride=argumentFormat(_element).resource ? 0 : f.size/f.count;
        if (_element==MTLDataTypePointer) _pointer=[[xMetalArgumentPointer alloc] initWithLayout:f];
        if (_element==MTLDataTypeTexture) _texture=[[xMetalArgumentTexture alloc] initWithLayout:f];
        if ((_element==MTLDataTypePointer && !_pointer) || (_element==MTLDataTypeTexture && !_texture)) return nil;
    }
    return self;
}
- (MTLDataType)dataType { return MTLDataTypeArray; }
- (NSUInteger)arrayLength { return _length; }
- (NSUInteger)stride { return _stride; }
- (NSUInteger)argumentIndexStride { return 1; }
- (MTLDataType)elementType { return _element; }
- (MTLPointerType *)elementPointerType { return _pointer; }
- (MTLTextureReferenceType *)elementTextureReferenceType { return _texture; }
- (MTLStructType *)elementStructType { return _struct; }
@end

@interface xMetalArgumentMember : MTLStructMember
- (instancetype)initWithLayout:(const air::ArgumentField &)field;
@end
@implementation xMetalArgumentMember {
    NSString *_fieldName;
    NSUInteger _byteOffset,_slot;
    MTLDataType _fieldType;
    MTLArrayType *_array;
    MTLStructType *_wrapper;
    MTLPointerType *_pointer;
    MTLTextureReferenceType *_texture;
}
- (instancetype)initWithLayout:(const air::ArgumentField &)f
{
    if ((self=[super init])) {
        _fieldName=[NSString stringWithUTF8String:f.name.c_str()];
        _byteOffset=f.offset;
        _slot=f.index;
        if (f.kind=="air.struct") {
            if (!_fieldName || !f.count) return nil;
            if (f.count>1 || f.name=="__elems") {
                _array=[[xMetalArgumentArray alloc] initWithLayout:f];
                if (!_array) return nil;
                _fieldType=MTLDataTypeArray;
            } else {
                _wrapper=[[xMetalArgumentStruct alloc] initWithLayout:f];
                if (!_wrapper) return nil;
                _fieldType=MTLDataTypeStruct;
            }
            return self;
        }
        _fieldType=argumentType(f);
        if (!_fieldName || !f.count || !argumentFormat(_fieldType).size ||
            argumentFormat(_fieldType).size*f.count!=f.size) return nil;
        if (f.arrayWrapper) {
            air::ArgumentField wrapper;
            wrapper.members.push_back(f);
            auto &item=wrapper.members.back();
            item.arrayWrapper=false;
            item.name="__elems";
            item.index=0;
            item.offset=0;
            _wrapper=[[xMetalArgumentStruct alloc] initWithLayout:wrapper];
            if (!_wrapper) return nil;
            _fieldType=MTLDataTypeStruct;
        } else if (f.count>1 || f.name=="__elems") {
            _array=[[xMetalArgumentArray alloc] initWithLayout:f];
            if (!_array) return nil;
            _fieldType=MTLDataTypeArray;
        } else if (_fieldType==MTLDataTypePointer) {
            _pointer=[[xMetalArgumentPointer alloc] initWithLayout:f];
            if (!_pointer) return nil;
        } else if (_fieldType==MTLDataTypeTexture) {
            _texture=[[xMetalArgumentTexture alloc] initWithLayout:f];
            if (!_texture) return nil;
        }
    }
    return self;
}
- (NSString *)name { return _fieldName; }
- (NSUInteger)offset { return _byteOffset; }
- (NSUInteger)argumentIndex { return _slot; }
- (MTLDataType)dataType { return _fieldType; }
- (MTLArrayType *)arrayType { return _array; }
- (MTLStructType *)structType { return _wrapper; }
- (MTLPointerType *)pointerType { return _pointer; }
- (MTLTextureReferenceType *)textureReferenceType { return _texture; }
@end

@implementation xMetalArgumentStruct {
    NSArray<MTLStructMember *> *_fields;
}
- (instancetype)initWithLayout:(const air::ArgumentField &)f
{
    if ((self=[super init])) {
        auto members=[NSMutableArray array];
        for (const auto &field:f.members) {
            auto m=[[xMetalArgumentMember alloc] initWithLayout:field];
            if (!m) return nil;
            [members addObject:m];
        }
        _fields=[members copy];
    }
    return self;
}
- (MTLDataType)dataType { return MTLDataTypeStruct; }
- (NSArray *)members { return _fields; }
- (MTLStructMember *)memberByName:(NSString *)name
{
    for (MTLStructMember *m in _fields) if ([m.name isEqual:name]) return m;
    return nil;
}
@end

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
@interface xMetalBufferBinding : NSObject <MTLBufferBinding>
- (instancetype)initWithLayout:(const air::ArgumentField &)field;
- (MTLArgument *)legacyArgument;
@end
@interface xMetalLegacyArgument : MTLArgument
@property(nonatomic,strong) xMetalBufferBinding *binding;
@end
@implementation xMetalLegacyArgument
- (NSString *)name { return _binding.name; }
- (MTLArgumentType)type { return MTLArgumentTypeBuffer; }
- (NSUInteger)index { return _binding.index; }
- (MTLBindingAccess)access { return _binding.access; }
- (BOOL)isActive { return _binding.isUsed; }
- (NSUInteger)bufferDataSize { return _binding.bufferDataSize; }
- (NSUInteger)bufferAlignment { return _binding.bufferAlignment; }
- (MTLDataType)bufferDataType { return _binding.bufferDataType; }
- (MTLStructType *)bufferStructType { return _binding.bufferStructType; }
- (MTLPointerType *)bufferPointerType { return _binding.bufferPointerType; }
@end

@implementation xMetalBufferBinding {
    MTLPointerType *_pointer;
    NSString *_identifier;
    NSUInteger _slot;
}
- (instancetype)initWithLayout:(const air::ArgumentField &)f
{
    if ((self=[super init])) {
        _pointer=[[xMetalArgumentPointer alloc] initWithLayout:f];
        _identifier=[NSString stringWithUTF8String:f.name.c_str()];
        _slot=f.index;
        if (!_pointer || !_identifier) return nil;
    }
    return self;
}
- (NSString *)name { return _identifier; }
- (MTLBindingType)type { return MTLBindingTypeBuffer; }
- (NSUInteger)index { return _slot; }
- (MTLBindingAccess)access { return _pointer.access; }
- (BOOL)isUsed { return YES; }
- (BOOL)isArgument { return YES; }
- (NSUInteger)bufferDataSize { return _pointer.dataSize; }
- (NSUInteger)bufferAlignment { return _pointer.alignment; }
- (MTLDataType)bufferDataType { return _pointer.elementType; }
- (MTLStructType *)bufferStructType { return _pointer.elementStructType; }
- (MTLPointerType *)bufferPointerType { return _pointer; }
- (MTLArgument *)legacyArgument
{
    auto result=[xMetalLegacyArgument new];
    result.binding=self;
    return result;
}
@end
#pragma clang diagnostic pop

namespace {
struct ArgumentSlot {
    MTLDataType type;
    NSUInteger count, offset, stride;
    MTLPointerType *nested=nil;
};

const char *argumentClass(MTLDataType type)
{
    switch (type) {
    case MTLDataTypeTexture: return "xMetalTexture";
    case MTLDataTypeSampler: return "xMetalSamplerState";
    case MTLDataTypeComputePipeline: return "xMetalComputePipelineState";
    case MTLDataTypeRenderPipeline: return "xMetalRenderPipelineState";
    case MTLDataTypeDepthStencilState: return "xMetalDepthStencilState";
    case MTLDataTypeIndirectCommandBuffer: return "xMetalIndirectCommandBuffer";
    case MTLDataTypeVisibleFunctionTable: return "xMetalVisibleFunctionTable";
    case MTLDataTypeIntersectionFunctionTable: return "xMetalIntersectionFunctionTable";
    case MTLDataTypePrimitiveAccelerationStructure:
    case MTLDataTypeInstanceAccelerationStructure: return "xMetalAccelerationStructure";
    default: return nullptr;
    }
}
}

@interface xMetalArgumentEncoder : NSObject <MTLArgumentEncoder>
- (instancetype)initWithDevice:(xMetalDevice *)device descriptors:(NSArray<MTLArgumentDescriptor *> *)args;
- (instancetype)initWithDevice:(xMetalDevice *)device structure:(MTLStructType *)structure
                        length:(NSUInteger)length alignment:(NSUInteger)alignment;
@end

@implementation xMetalArgumentEncoder {
    std::map<NSUInteger,ArgumentSlot> _slots;
    xMetalBuffer *_target;
    NSUInteger _start;
}
@synthesize label=_label, device=_device, encodedLength=_encodedLength, alignment=_alignment;
- (BOOL)addSlot:(ArgumentSlot)slot index:(NSUInteger)index
{
    const auto count=slot.count;
    if (!count || index>NSUIntegerMax-count) return NO;
    auto it=_slots.lower_bound(index);
    if (it!=_slots.end() && it->first<index+count) return NO;
    if (it!=_slots.begin()) {
        const auto &prev=*std::prev(it);
        if (prev.first+prev.second.count>index) return NO;
    }
    try { _slots.emplace_hint(it,index,slot); }
    catch (const std::bad_alloc &) { return NO; }
    return YES;
}
- (instancetype)initWithDevice:(xMetalDevice *)device descriptors:(NSArray<MTLArgumentDescriptor *> *)args
{
    if (!(self=[super init]) || !args.count) return nil;
    _device=(id)device;
    const NSUInteger limit=device.maxBufferLength;
    const Class expected=object_getClass([MTLArgumentDescriptor argumentDescriptor]);
    for (MTLArgumentDescriptor *input in [args copy]) {
        if (object_getClass(input)!=expected) return nil;
        MTLArgumentDescriptor *d=[input copy];
        const auto format=argumentFormat(d.dataType);
        const NSUInteger count=d.arrayLength ?: 1;
        const NSUInteger align=d.constantBlockAlignment ?: format.align;
        if (!format.size || align<format.align || align&(align-1) || align>limit ||
            (format.resource && d.constantBlockAlignment) || _encodedLength>NSUIntegerMax-(align-1))
            return nil;
        _alignment=std::max(_alignment,align);
        const auto start=(_encodedLength+align-1)&~(align-1);
        if (start>limit || count>(limit-start)/format.size ||
            ![self addSlot:{d.dataType,count,start,format.size} index:d.index]) return nil;
        _encodedLength=start+count*format.size;
    }
    if (_encodedLength>NSUIntegerMax-(_alignment-1)) return nil;
    _encodedLength=(_encodedLength+_alignment-1)&~(_alignment-1);
    return _encodedLength<=limit ? self : nil;
}
- (instancetype)initWithDevice:(xMetalDevice *)device structure:(MTLStructType *)structure
                        length:(NSUInteger)length alignment:(NSUInteger)alignment
{
    if (!(self=[super init]) || !structure.members.count || !length || length>device.maxBufferLength ||
        !alignment || (alignment&(alignment-1)) || (length%alignment)) return nil;
    _device=(id)device;
    _encodedLength=length;
    _alignment=alignment;
    NSUInteger end=0;
    for (MTLStructMember *m in structure.members) {
        auto field=m;
        if (m.dataType==MTLDataTypeStruct) {
            field=[m.structType memberByName:@"__elems"];
            if (m.structType.members.count!=1 || !field || field.offset || field.argumentIndex ||
                field.dataType!=MTLDataTypeArray) return nil;
        }
        auto array=field.dataType==MTLDataTypeArray ? field.arrayType : nil;
        auto t=array ? array.elementType : m.dataType;
        const auto format=argumentFormat(t);
        auto count=array ? array.arrayLength : 1;
        auto stride=array && (!format.resource || array.stride) ? array.stride : format.size;
        if (!format.size || !count || (array && array.argumentIndexStride!=1) || stride<format.size ||
            stride%format.align || m.offset<end || m.offset>length || m.offset%format.align ||
            count>(length-m.offset)/stride || alignment<format.align) return nil;
        MTLPointerType *ptr=t==MTLDataTypePointer ? (array ? array.elementPointerType : m.pointerType) : nil;
        if (![self addSlot:{t,count,m.offset,stride,ptr} index:m.argumentIndex]) return nil;
        end=m.offset+count*stride;
    }
    return self;
}
- (ArgumentSlot)field:(NSUInteger)index
{
    auto it=_slots.upper_bound(index);
    argumentCheck(it!=_slots.begin());
    --it;
    auto result=it->second;
    const auto step=index-it->first;
    argumentCheck(step<result.count);
    result.offset+=step*result.stride;
    return result;
}
- (void)setArgumentBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset
{
    [self setArgumentBuffer:buffer startOffset:offset arrayElement:0];
}
- (void)setArgumentBuffer:(id<MTLBuffer>)buffer startOffset:(NSUInteger)start arrayElement:(NSUInteger)element
{
    if (!buffer) { _target=nil; _start=0; return; }
    argumentCheck(object_getClass(buffer)==xMetalBuffer.class && buffer.device==_device && !buffer.isAliasable &&
                  buffer.contents && buffer.gpuAddress && !(buffer.gpuAddress%_alignment) &&
                  start%_alignment==0 && start<=buffer.length && element<(buffer.length-start)/_encodedLength);
    _target=(xMetalBuffer *)buffer;
    _start=start+element*_encodedLength;
}
- (void *)constantDataAtIndex:(NSUInteger)index
{
    const auto field=[self field:index];
    argumentCheck(_target.contents && !_target.isAliasable && !argumentFormat(field.type).resource);
    return static_cast<uint8_t *>(_target.contents)+_start+field.offset;
}
- (id<MTLArgumentEncoder>)newArgumentEncoderForBufferAtIndex:(NSUInteger)index
{
    auto pointer=[self field:index].nested;
    if (!pointer.elementIsArgumentBuffer) return nil;
    return [[xMetalArgumentEncoder alloc] initWithDevice:(xMetalDevice *)_device structure:pointer.elementStructType
                                                 length:pointer.dataSize alignment:pointer.alignment];
}
- (uint64_t)encode:(id)object field:(const ArgumentSlot &)field offset:(NSUInteger)offset
{
    if (!object) return 0;
    const auto t=field.type;
    if (t==MTLDataTypePointer) {
        xMetalBuffer *b=object;
        argumentCheck(object_getClass(object)==xMetalBuffer.class && (id)b.device==_device &&
                      !b.isAliasable && b.gpuAddress && offset<b.length && offset<=UINT64_MAX-b.gpuAddress);
        // Reflection describes the pointee, not the 64-bit address slot.
        // A nested table needs a whole element even for a suballocation.
        const auto alignment=field.nested.alignment;
        const auto bytes=field.nested.dataSize;
        argumentCheck((!alignment || !((b.gpuAddress+offset)%alignment)) && bytes<=b.length-offset);
        return b.gpuAddress+offset;
    }
    const char *name=argumentClass(t);
    argumentCheck(name && object_getClass(object)==objc_lookUpClass(name) &&
                  [object respondsToSelector:@selector(gpuResourceID)] && [(id<MTLResource>)object device]==_device);
    if (t==MTLDataTypeSampler) argumentCheck([(xMetalSamplerState *)object supportArgumentBuffers]);
    auto token=[(id<MTLTexture>)object gpuResourceID];
    argumentCheck(token._impl && xMetalResolveResourceID((xMetalDevice *)_device,token)==object);
    return token._impl;
}
- (void)bind:(id __unsafe_unretained const *)objects offsets:(const NSUInteger *)offsets
       range:(NSRange)range type:(MTLDataType)t
{
    if (!range.length) return;
    argumentCheck(_target.contents && !_target.isAliasable && objects && range.length<=_encodedLength/8 &&
                  range.location<=NSUIntegerMax-range.length && (t!=MTLDataTypePointer || offsets));
    struct Write { NSUInteger at; uint64_t value; };
    Write single{};
    std::unique_ptr<Write[]> batch;
    if (range.length>1) {
        batch.reset(new(std::nothrow) Write[range.length]);
        if (!batch) [NSException raise:NSMallocException format:@"Metal argument array allocation failed"];
    }
    auto writes=batch ? batch.get() : &single;
    for (NSUInteger i=0;i<range.length;++i) {
        auto field=[self field:range.location+i];
        argumentCheck(field.type==t);
        writes[i]={field.offset,[self encode:objects[i] field:field offset:offsets ? offsets[i] : 0]};
    }
    auto dst=static_cast<uint8_t *>(_target.contents)+_start;
    for (NSUInteger i=0;i<range.length;++i) memcpy(dst+writes[i].at,&writes[i].value,8);
}
- (void)setBuffer:(id<MTLBuffer>)b offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
    __unsafe_unretained id obj=b;
    [self bind:&obj offsets:&offset range:NSMakeRange(index,1) type:MTLDataTypePointer];
}
- (void)setBuffers:(const id<MTLBuffer> __unsafe_unretained *)buffers offsets:(const NSUInteger *)offsets
         withRange:(NSRange)range
{
    [self bind:buffers offsets:offsets range:range type:MTLDataTypePointer];
}
#define XMETAL_ARGUMENT_SETTERS(Name,Kind) \
- (void)set##Name:(id<MTL##Name>)v atIndex:(NSUInteger)i \
{ \
    __unsafe_unretained id obj=v; \
    [self bind:&obj offsets:nullptr range:NSMakeRange(i,1) type:MTLDataType##Kind]; \
} \
- (void)set##Name##s:(const id<MTL##Name> __unsafe_unretained *)v withRange:(NSRange)r \
{ \
    [self bind:v offsets:nullptr range:r type:MTLDataType##Kind]; \
}
XMETAL_ARGUMENT_SETTERS(Texture,Texture)
XMETAL_ARGUMENT_SETTERS(SamplerState,Sampler)
XMETAL_ARGUMENT_SETTERS(RenderPipelineState,RenderPipeline)
XMETAL_ARGUMENT_SETTERS(ComputePipelineState,ComputePipeline)
XMETAL_ARGUMENT_SETTERS(DepthStencilState,DepthStencilState)
XMETAL_ARGUMENT_SETTERS(IndirectCommandBuffer,IndirectCommandBuffer)
XMETAL_ARGUMENT_SETTERS(VisibleFunctionTable,VisibleFunctionTable)
XMETAL_ARGUMENT_SETTERS(IntersectionFunctionTable,IntersectionFunctionTable)
#undef XMETAL_ARGUMENT_SETTERS
- (void)setAccelerationStructure:(id<MTLAccelerationStructure>)value atIndex:(NSUInteger)index
{
    auto type=[self field:index].type;
    argumentCheck(type==MTLDataTypePrimitiveAccelerationStructure || type==MTLDataTypeInstanceAccelerationStructure);
    __unsafe_unretained id obj=value;
    [self bind:&obj offsets:nullptr range:NSMakeRange(index,1) type:type];
}
@end

@implementation xMetalDevice (ArgumentBuffers)
- (MTLArgumentBuffersTier)argumentBuffersSupport { return MTLArgumentBuffersTier1; }
- (id<MTLArgumentEncoder>)newArgumentEncoderWithArguments:(NSArray<MTLArgumentDescriptor *> *)args
{
    return [[xMetalArgumentEncoder alloc] initWithDevice:self descriptors:args];
}
- (id<MTLArgumentEncoder>)newArgumentEncoderWithBufferBinding:(id<MTLBufferBinding>)binding
{
    if (![binding conformsToProtocol:@protocol(MTLBufferBinding)] || binding.type!=MTLBindingTypeBuffer ||
        binding.bufferDataType!=MTLDataTypeStruct) return nil;
    return [[xMetalArgumentEncoder alloc] initWithDevice:self structure:binding.bufferStructType
                                                  length:binding.bufferDataSize alignment:binding.bufferAlignment];
}
@end
