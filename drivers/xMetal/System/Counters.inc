// SPDX-License-Identifier: BSD-2-Clause-Patent
@interface xMetalCounter : NSObject <MTLCounter>
@end
@implementation xMetalCounter
- (NSString *)name { return MTLCommonCounterTimestamp; }
@end

@interface xMetalCounterSet : NSObject <MTLCounterSet>
@end
@implementation xMetalCounterSet
- (NSString *)name { return MTLCommonCounterSetTimestamp; }
- (NSArray *)counters { return @[[xMetalCounter new]]; }
@end

@interface xMetalCounterStorage : NSObject
@property(nonatomic,readonly) xMetalBuffer *storage;
- (instancetype)initWithDevice:(xMetalDevice *)device count:(NSUInteger)count;
- (BOOL)valid:(NSRange)range;
- (NSData *)resolve:(NSRange)range;
@end
@implementation xMetalCounterStorage
- (instancetype)initWithDevice:(xMetalDevice *)device count:(NSUInteger)n
{
    if (!n || n>device.maxBufferLength/8 || !(self=[super init])) return nil;
    _storage=[device newBufferWithLength:n*8 options:MTLResourceStorageModeShared];
    if (!_storage.contents) return nil;
    memset(_storage.contents,0,n*8);
    return self;
}
- (BOOL)valid:(NSRange)r
{
    const auto count=_storage.length/8;
    return r.location<=count && r.length<=count-r.location;
}
- (NSData *)resolve:(NSRange)r
{
    if (![self valid:r]) return nil;
    return [NSData dataWithBytes:static_cast<uint64_t *>(_storage.contents)+r.location length:r.length*8];
}
@end

@interface xMetalCounterSampleBuffer : xMetalCounterStorage <MTLCounterSampleBuffer>
@property(nonatomic,strong) NSString *label;
@property(nonatomic) BOOL gpuOnly;
@end
@implementation xMetalCounterSampleBuffer
- (id<MTLDevice>)device { return (id)self.storage.device; }
- (NSUInteger)sampleCount { return self.storage.length/8; }
- (NSData *)resolveCounterRange:(NSRange)r { return _gpuOnly ? nil : [self resolve:r]; }
@end

@interface xMetal4CounterHeap : xMetalCounterStorage <MTL4CounterHeap>
@end
@implementation xMetal4CounterHeap
@synthesize label=_label;
- (MTL4CounterHeapType)type { return MTL4CounterHeapTypeTimestamp; }
- (NSUInteger)count { return self.storage.length/8; }
- (NSData *)resolveCounterRange:(NSRange)r { return [self resolve:r]; }
- (void)invalidateCounterRange:(NSRange)r
{
    if (![self valid:r]) [NSException raise:NSInvalidArgumentException format:@"Invalid timestamp range"];
    memset(static_cast<uint64_t *>(self.storage.contents)+r.location,0,r.length*8);
}
@end

@implementation xMetalDevice (Counters)
- (uint64_t)queryTimestampFrequency { return 19200000; }
- (void)sampleTimestamps:(MTLTimestamp *)cpuTimestamp gpuTimestamp:(MTLTimestamp *)gpuTimestamp
{
    uint64_t cpu=0,gpu=0;
    if (!self.session || self.session->sampleTime(cpu,gpu)) cpu=gpu=0;
    if (cpuTimestamp) *cpuTimestamp=cpu;
    if (gpuTimestamp) *gpuTimestamp=gpu;
}
- (NSUInteger)sizeOfCounterHeapEntry:(MTL4CounterHeapType)type
{ return type==MTL4CounterHeapTypeTimestamp ? sizeof(MTL4TimestampHeapEntry) : 0; }
- (id<MTL4CounterHeap>)newCounterHeapWithDescriptor:(MTL4CounterHeapDescriptor *)d error:(NSError **)error
{
    if (error) *error=nil;
    BOOL valid=[d isKindOfClass:MTL4CounterHeapDescriptor.class] && d.type==MTL4CounterHeapTypeTimestamp &&
        d.count && d.count<=self.maxBufferLength/8;
    auto h=valid ? [[xMetal4CounterHeap alloc] initWithDevice:self count:d.count] : nil;
    if (!h && error) *error=[NSError errorWithDomain:MTLCounterErrorDomain
        code:valid ? MTLCounterSampleBufferErrorOutOfMemory : MTLCounterSampleBufferErrorInvalid userInfo:nil];
    return h;
}
- (id<MTLCounterSampleBuffer>)newCounterSampleBufferWithDescriptor:(MTLCounterSampleBufferDescriptor *)d
                                                            error:(NSError **)error
{
    if (error) *error=nil;
    BOOL valid=[d isKindOfClass:MTLCounterSampleBufferDescriptor.class] &&
        object_getClass(d.counterSet)==xMetalCounterSet.class && d.sampleCount && d.sampleCount<=self.maxBufferLength/8 &&
        (d.storageMode==MTLStorageModeShared || d.storageMode==MTLStorageModePrivate);
    auto samples=valid ? [[xMetalCounterSampleBuffer alloc] initWithDevice:self count:d.sampleCount] : nil;
    if (!samples) {
        if (error) *error=[NSError errorWithDomain:MTLCounterErrorDomain
            code:valid ? MTLCounterSampleBufferErrorOutOfMemory : MTLCounterSampleBufferErrorInvalid userInfo:nil];
        return nil;
    }
    samples.label=[d.label copy];
    samples.gpuOnly=d.storageMode==MTLStorageModePrivate;
    memset(samples.storage.contents,0xff,samples.storage.length);
    return samples;
}
@end

@interface xMetalTimestamp : NSObject <xMetalRecordedWork>
@property(nonatomic,strong) xMetalBuffer *storage;
@property(nonatomic) NSUInteger index;
@property(nonatomic) BOOL barrier;
@end
@implementation xMetalTimestamp
- (IOReturn)appendToBatch:(Session::Batch &)batch
{ return batch.timestamp(_storage.backing,8*_index,_barrier); }
- (xMetalResolveWork)borrowResources:(BorrowedResources &)resources
{
    auto handle=resources.bind(_storage);
    const auto index=_index;
    BOOL barrier=_barrier;
    return ^id<xMetalRecordedWork>(NSArray *items) {
        auto work=[xMetalTimestamp new];
        work.storage=handle(items);
        work.index=index;
        work.barrier=barrier;
        return work;
    };
}
@end
