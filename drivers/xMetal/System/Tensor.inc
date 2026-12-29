// SPDX-License-Identifier: BSD-2-Clause-Patent
namespace {
struct TensorLayout {
    NSUInteger rank=0,bits=0,alignment=0,bytes=0;
    NSUInteger size[MTL_TENSOR_MAX_RANK]{}, step[MTL_TENSOR_MAX_RANK]{};
    bool read(MTLTensorExtents *dims,MTLTensorExtents *strides,MTLTensorDataType type,bool cpu=false)
    {
        if (![dims isKindOfClass:MTLTensorExtents.class] || dims.rank>MTL_TENSOR_MAX_RANK ||
            (strides && (![strides isKindOfClass:MTLTensorExtents.class] || strides.rank!=dims.rank))) return false;
        rank=dims.rank;
        bool block=false;
        switch (type) {
        case MTLTensorDataTypeFloat32: case MTLTensorDataTypeInt32: case MTLTensorDataTypeUInt32: bits=32; break;
        case MTLTensorDataTypeFloat16: case MTLTensorDataTypeBFloat16:
        case MTLTensorDataTypeInt16: case MTLTensorDataTypeUInt16: bits=16; break;
        case MTLTensorDataTypeInt8: case MTLTensorDataTypeUInt8: bits=8; break;
        case MTLTensorDataTypeMetalFloat8E4M3: case MTLTensorDataTypeMetalFloat8E5M2: bits=8; block=true; break;
        case MTLTensorDataTypeMetalFloat4E2M1: case MTLTensorDataTypeUInt4:
        case MTLTensorDataTypeInt4: bits=4; block=true; break;
        case MTLTensorDataTypeUInt2: case MTLTensorDataTypeInt2: bits=2; block=true; break;
        default: return false;
        }
        if (block && !rank) return false;
        alignment=block ? 128 : bits/8;
        NSUInteger elements=1;
        for (NSUInteger i=0;i<rank;++i) {
            const auto dim=[dims extentAtDimensionIndex:i];
            if (dim<=0 || (!i && block && !cpu && dim%32)) return false;
            size[i]=NSUInteger(dim);
            if (strides) {
                const auto s=[strides extentAtDimensionIndex:i];
                if (s<=0 || NSUInteger(s)<elements || (!i && !cpu && s!=1)) return false;
                step[i]=NSUInteger(s);
            } else {
                const auto mask=i && block ? (1024/bits)-1 : 0;
                step[i]=(elements+mask)&~mask;
            }
            if (step[i]>NSUIntegerMax/bits/size[i]) return false;
            elements=step[i]*size[i];
            if (i && step[i]*bits%(block && !cpu ? 1024 : 8)) return false;
            if (!i && size[i]*bits%8) return false;
        }
        bytes=elements*bits/8;
        return bytes>0;
    }
    bool descriptor(MTLTensorDescriptor *d)
    {
        return d && !d.auxiliaryPlanes && d.usage && !(d.usage & ~(MTLTensorUsageCompute|MTLTensorUsageRender|MTLTensorUsageMachineLearning)) &&
               (!(d.usage&MTLTensorUsageMachineLearning) ||
                (d.dataType==MTLTensorDataTypeFloat32 || d.dataType==MTLTensorDataTypeFloat16)) &&
               (d.resourceOptions==MTLResourceStorageModeShared || d.resourceOptions==MTLResourceHazardTrackingModeTracked) &&
               read(d.dimensions,d.strides,d.dataType);
    }
};

// Store contiguous runs in bytes. Only the non-contiguous axes need division.
struct TensorSlice {
    NSUInteger base=0,bytes=0,run=0,span=0,axes=0;
    NSUInteger size[MTL_TENSOR_MAX_RANK]{},stride[MTL_TENSOR_MAX_RANK]{};
    bool plan(const TensorLayout &l,NSUInteger offset,MTLTensorExtents *origin,MTLTensorExtents *dims)
    {
        if (![dims isKindOfClass:MTLTensorExtents.class] || dims.rank!=l.rank ||
            (origin && (![origin isKindOfClass:MTLTensorExtents.class] || origin.rank!=l.rank))) return false;
        base=offset;
        const auto group=l.bits<8 ? 8/l.bits : 1;
        bytes=span=run=group*l.bits/8;
        for (NSUInteger i=0;i<l.rank;++i) {
            const auto x=[origin extentAtDimensionIndex:i], n=[dims extentAtDimensionIndex:i];
            if (x<0 || n<=0 || NSUInteger(x)>=l.size[i] || NSUInteger(n)>l.size[i]-NSUInteger(x)) return false;
            if (!i && (x%group || n%group)) return false;
            // For sub-byte formats the innermost CPU stride advances whole packed bytes.
            const NSUInteger count=i ? n : n/group;
            const auto step=l.step[i]*l.bits*(i?1:group)/8;
            base+=NSUInteger(x)*l.step[i]*l.bits/8;
            span+=(count-1)*step;
            bytes*=count;
            if (count==1) continue;
            if (!axes && step==run) run*=count;
            else { size[axes]=count; stride[axes++]=step; }
        }
        return true;
    }
    NSUInteger at(NSUInteger pos) const
    {
        auto address=base+pos%run;
        pos/=run;
        for (NSUInteger i=0;pos && i<axes;++i) {
            address+=(pos%size[i])*stride[i];
            pos/=size[i];
        }
        return address;
    }
    bool overlaps(const TensorSlice &other) const
    {
        if (base+span<=other.base || other.base+other.span<=base) return false;
        // Runs are ordered by increasing address. Padding between runs is not accessed.
        for (NSUInteger i=0,j=0;i<bytes && j<other.bytes;) {
            const auto x=at(i),y=other.at(j);
            if (x+run<=y) i+=run;
            else if (y+other.run<=x) j+=other.run;
            else return true;
        }
        return false;
    }
    template<class F> bool transfer(const TensorSlice &dst,F copy) const
    {
        if (bytes!=dst.bytes) return false;
        for (NSUInteger i=0;i<bytes;) {
            const auto n=std::min({run-i%run,dst.run-i%dst.run,bytes-i});
            if (!copy(at(i),dst.at(i),n)) return false;
            i+=n;
        }
        return true;
    }
};

id<MTLTensor> tensorError(NSError **error,NSString *reason,MTLTensorError code=MTLTensorErrorInvalidDescriptor)
{
    if (error) *error=[NSError errorWithDomain:MTLTensorDomain code:code
                                      userInfo:@{NSLocalizedDescriptionKey:reason}];
    return nil;
}
}

@interface xMetalTensor : NSObject <MTLTensor> {
@public
    xMetalBuffer *_storage;
    TensorLayout _layout;
}
@property (atomic,copy) NSString *label;
@property (readonly) MTLTensorExtents *dimensions, *strides;
@property (readonly) MTLTensorUsage usage;
@property (readonly) MTLTensorDataType dataType;
@property (readonly) NSUInteger bufferOffset;
@property (readonly) id<MTLBuffer> buffer;
@end

@implementation xMetalTensor
- (instancetype)initWithDescriptor:(MTLTensorDescriptor *)d layout:(const TensorLayout &)layout
                           storage:(xMetalBuffer *)storage offset:(NSUInteger)offset standalone:(BOOL)standalone
{
    if ((self=[super init])) {
        _layout=layout;
        _storage=storage;
        _dimensions=d.dimensions;
        _dataType=d.dataType;
        _usage=d.usage;
        if (!standalone) {
            _buffer=(id)storage;
            _bufferOffset=offset;
            _strides=layout.rank ? d.strides : nil;
        }
    }
    return self;
}
- (id<MTLDevice>)device { return (id)_storage.device; }
- (Buffer *)backing { return _storage.backing; }
- (MTLCPUCacheMode)cpuCacheMode { return _storage.cpuCacheMode; }
- (MTLStorageMode)storageMode { return _storage.storageMode; }
- (MTLResourceOptions)resourceOptions { return _storage.resourceOptions; }
- (MTLHazardTrackingMode)hazardTrackingMode { return _storage.hazardTrackingMode; }
- (id<MTLHeap>)heap { return (id)_storage.heap; }
- (NSUInteger)heapOffset { return _storage.heapOffset; }
- (NSUInteger)allocatedSize { return _storage.allocatedSize; }
- (MTLResourceID)gpuResourceID { return xMetalIDForResource(_storage.device,self); }
- (NSArray<id<MTLTensorAuxiliaryPlane>> *)auxiliaryPlanes { return @[]; }
- (BOOL)isAliasable { return _storage.isAliasable; }
- (void)makeAliasable
{
    if (![_storage respondsToSelector:_cmd]) [NSException raise:NSInvalidArgumentException format:@"Tensor cannot alias"];
    [(id<MTLResource>)_storage makeAliasable];
}
- (kern_return_t)setOwnerWithIdentity:(task_id_token_t)token
{
    return [_storage respondsToSelector:_cmd] ? [(id<MTLResource>)_storage setOwnerWithIdentity:token] : KERN_NOT_SUPPORTED;
}
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state
{
    if (_storage.heap) return [_storage.heap setPurgeableState:state];
    return [_storage respondsToSelector:_cmd] ? [(id<MTLResource>)_storage setPurgeableState:state] : MTLPurgeableStateNonVolatile;
}
- (void)copyOrigin:(MTLTensorExtents *)origin dimensions:(MTLTensorExtents *)dims plane:(MTLTensorPlaneType)plane
             bytes:(void *)bytes strides:(MTLTensorExtents *)strides write:(BOOL)write
{
    TensorLayout cpu{};
    TensorSlice a{},b{};
    const auto ptr=uintptr_t(bytes),base=uintptr_t(_storage.contents),end=base+_storage.length;
    if (plane!=MTLTensorPlaneTypeData || !ptr || !base || !origin || !strides ||
        !cpu.read(dims,strides,_dataType,true) || !a.plan(_layout,base+_bufferOffset,origin,dims) ||
        !b.plan(cpu,ptr,nil,dims) || ptr>UINTPTR_MAX-b.span ||
        (ptr<end && base<ptr+b.span && (ptr<base || ptr+b.span>end || a.overlaps(b))))
        [NSException raise:NSInvalidArgumentException format:@"Invalid tensor slice or strides"];
    a.transfer(b,[&](auto x,auto y,auto n) {
        auto p=reinterpret_cast<void *>(x),q=reinterpret_cast<void *>(y);
        std::memcpy(write?p:q,write?q:p,n);
        return true;
    });
}
- (void)replaceSliceOrigin:(MTLTensorExtents *)o sliceDimensions:(MTLTensorExtents *)d
                 withBytes:(const void *)bytes strides:(MTLTensorExtents *)s
{
    [self copyOrigin:o dimensions:d plane:MTLTensorPlaneTypeData bytes:const_cast<void *>(bytes) strides:s write:YES];
}
- (void)replaceSliceOrigin:(MTLTensorExtents *)o sliceDimensions:(MTLTensorExtents *)d
                     plane:(MTLTensorPlaneType)p withBytes:(const void *)bytes strides:(MTLTensorExtents *)s
{
    [self copyOrigin:o dimensions:d plane:p bytes:const_cast<void *>(bytes) strides:s write:YES];
}
- (void)getBytes:(void *)bytes strides:(MTLTensorExtents *)s fromSliceOrigin:(MTLTensorExtents *)o
 sliceDimensions:(MTLTensorExtents *)d
{
    [self copyOrigin:o dimensions:d plane:MTLTensorPlaneTypeData bytes:bytes strides:s write:NO];
}
- (void)getBytes:(void *)bytes strides:(MTLTensorExtents *)s fromSliceOrigin:(MTLTensorExtents *)o
 sliceDimensions:(MTLTensorExtents *)d plane:(MTLTensorPlaneType)p
{
    [self copyOrigin:o dimensions:d plane:p bytes:bytes strides:s write:NO];
}
@end

namespace {
MTLTensorDescriptor *tensorDescriptor(MTLTensorDescriptor *d)
{
    if (![d isKindOfClass:MTLTensorDescriptor.class]) return nil;
    MTLTensorDescriptor *copy=[d copy];
    return [copy isKindOfClass:MTLTensorDescriptor.class] ? copy : nil;
}
id<MTLTensor> tensorCreate(xMetalDevice *device,xMetalBuffer *buffer,MTLTensorDescriptor *input,
                           NSUInteger offset,NSError **error)
{
    if (error) *error=nil;
    auto d=tensorDescriptor(input);
    TensorLayout layout{};
    const bool standalone=!buffer;
    if (!layout.descriptor(d) || (standalone ? d.strides!=nil : layout.rank && !d.strides) ||
        layout.bytes>device.maxBufferLength)
        return tensorError(error,@"Invalid or unsupported single-plane shared tensor layout");
    // A840 storage descriptors span whole dwords. The public tensor
    // dimensions and host slice bounds never include this tail padding.
    const bool learning=d.usage&MTLTensorUsageMachineLearning;
    const auto span=learning ? (layout.bytes+3)&~NSUInteger(3) : layout.bytes;
    if (span<layout.bytes || (learning && offset%4))
        return tensorError(error,@"Invalid ML tensor backing alignment");
    if (standalone) {
        buffer=[device newBufferWithLength:span options:d.resourceOptions];
        if (!buffer) return tensorError(error,@"Tensor allocation failed",MTLTensorErrorInternalError);
    }
    if (!buffer.contents || buffer.device!=device || buffer.storageMode!=d.storageMode ||
        buffer.cpuCacheMode!=d.cpuCacheMode || offset%layout.alignment ||
        offset>buffer.length || span>buffer.length-offset)
        return tensorError(error,@"Tensor backing buffer has invalid alignment, options or length");
    return [[xMetalTensor alloc] initWithDescriptor:d layout:layout storage:buffer offset:offset standalone:standalone];
}
}

@implementation xMetalDevice (Tensor)
- (MTLSizeAndAlign)tensorSizeAndAlignWithDescriptor:(MTLTensorDescriptor *)descriptor
{
    TensorLayout layout{};
    auto d=tensorDescriptor(descriptor);
    if (!d.strides || !layout.descriptor(d) || layout.bytes>self.maxBufferLength) return {};
    return {layout.bytes,layout.alignment};
}
- (id<MTLTensor>)newTensorWithDescriptor:(MTLTensorDescriptor *)descriptor error:(NSError **)error
{
    return tensorCreate(self,nil,descriptor,0,error);
}
- (id<MTLTensor>)newTensorWithDescriptor:(MTLTensorDescriptor *)descriptor
                             attachments:(MTLTensorBufferAttachments *)attachments error:(NSError **)error
{
    if (![attachments isKindOfClass:MTLTensorBufferAttachments.class])
        return tensorError(error,@"Missing tensor attachments");
    MTLTensorBufferAttachments *a=[attachments copy];
    auto buffer=(xMetalBuffer *)[a bufferForPlane:MTLTensorPlaneTypeData];
    if (object_getClass(buffer)!=xMetalBuffer.class || [a bufferForPlane:MTLTensorPlaneTypeScales])
        return tensorError(error,@"Expected one xMetal data buffer");
    return tensorCreate(self,buffer,descriptor,[a offsetForPlane:MTLTensorPlaneTypeData],error);
}
@end

#if !defined(XMETAL_DRIVER_BUNDLE)
@implementation xMetalBuffer (Tensor)
- (id<MTLTensor>)newTensorWithDescriptor:(MTLTensorDescriptor *)descriptor offset:(NSUInteger)offset
                                   error:(NSError **)error
{
    return tensorCreate(self.device,self,descriptor,offset,error);
}
@end
#endif

@implementation xMetalBlitCommandEncoder (Tensor)
- (void)copyFromTensor:(id<MTLTensor>)source sourceOrigin:(MTLTensorExtents *)origin
      sourceDimensions:(MTLTensorExtents *)size toTensor:(id<MTLTensor>)destination
     destinationOrigin:(MTLTensorExtents *)target destinationDimensions:(MTLTensorExtents *)extent
{
    [self copyFromTensor:source sourceOrigin:origin sourceDimensions:size sourcePlane:MTLTensorPlaneTypeData
               toTensor:destination destinationOrigin:target destinationDimensions:extent
       destinationPlane:MTLTensorPlaneTypeData];
}
- (void)copyFromTensor:(id<MTLTensor>)source sourceOrigin:(MTLTensorExtents *)origin
      sourceDimensions:(MTLTensorExtents *)size sourcePlane:(MTLTensorPlaneType)sourcePlane
              toTensor:(id<MTLTensor>)destination destinationOrigin:(MTLTensorExtents *)target
 destinationDimensions:(MTLTensorExtents *)extent destinationPlane:(MTLTensorPlaneType)destinationPlane
{
    [self checkActive];
    auto src=(xMetalTensor *)source,dst=(xMetalTensor *)destination;
    TensorSlice a{},b{};
    if (sourcePlane!=MTLTensorPlaneTypeData || destinationPlane!=MTLTensorPlaneTypeData ||
        object_getClass(src)!=xMetalTensor.class || object_getClass(dst)!=xMetalTensor.class ||
        src.dataType!=dst.dataType || !origin || !target ||
        !a.plan(src->_layout,src.bufferOffset,origin,size) || !b.plan(dst->_layout,dst.bufferOffset,target,extent) ||
        a.bytes!=b.bytes) {
        [_owner recordEncoderError:kIOReturnBadArgument];
        return;
    }
    if (a.bytes/a.run>maxCopies || b.bytes/b.run>maxCopies) {
        [_owner recordEncoderError:kIOReturnUnsupported];
        return;
    }
    if (src->_storage.backing==dst->_storage.backing && a.overlaps(b)) {
        [_owner recordEncoderError:kIOReturnBadArgument];
        return;
    }
    NSUInteger count=0;
    if (!a.transfer(b,[&](auto x,auto y,auto n) {
            if (((x|y|n)&3) || ++count>maxCopies) return false;
            [_owner recordSource:src->_storage at:x destination:dst->_storage at:y length:n];
            return true;
        })) [_owner recordEncoderError:kIOReturnUnsupported];
}
@end
