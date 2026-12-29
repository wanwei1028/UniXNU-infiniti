// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <compression.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

namespace {
NSError *ioError(MTLIOError code, NSString *reason)
{
    return [NSError errorWithDomain:MTLIOErrorDomain code:code userInfo:@{NSLocalizedDescriptionKey:reason}];
}

bool readRange(int fd, void *dst, size_t bytes, uint64_t offset)
{
    auto p = static_cast<uint8_t *>(dst);
    while (bytes) {
        const auto n = pread(fd,p,std::min<size_t>(bytes,INT_MAX),offset);
        if (n<0 && errno==EINTR) continue;
        if (n<=0) return false;
        p+=n;
        offset+=n;
        bytes-=n;
    }
    return true;
}

struct IOChunk { uint8_t encoded; uint64_t offset, size; };
static_assert(sizeof(IOChunk)==24 && offsetof(IOChunk,offset)==8);
constexpr compression_algorithm ioAlgorithms[] = {
    COMPRESSION_ZLIB, COMPRESSION_LZFSE, COMPRESSION_LZ4_RAW, COMPRESSION_LZMA, COMPRESSION_LZBITMAP
};
}

@interface xMetalIOFileHandle : NSObject <MTLIOFileHandle>
@property(nonatomic,readonly) xMetalDevice *device;
- (instancetype)initWithDevice:(xMetalDevice *)device URL:(NSURL *)url algorithm:(compression_algorithm)algorithm;
- (BOOL)read:(void *)dst size:(NSUInteger)n offset:(NSUInteger)offset;
- (MTLIOStatus)load:(void *)dst size:(NSUInteger)n offset:(NSUInteger)offset cancel:(const std::atomic<bool> *)cancel;
@end

@implementation xMetalIOFileHandle {
    int _fd;
    uint64_t _length, _chunkSize;
    compression_algorithm _algorithm;
    std::vector<IOChunk> _chunks;
}
@synthesize label=_label;
- (instancetype)initWithDevice:(xMetalDevice *)device URL:(NSURL *)url algorithm:(compression_algorithm)algorithm
{
    if (!(self=[super init])) return nil;
    _fd=-1;
    if (!url.isFileURL || !url.fileSystemRepresentation) return nil;
    _fd=open(url.fileSystemRepresentation,O_RDONLY|O_NONBLOCK|O_CLOEXEC);
    struct stat st;
    if (_fd<0 || fstat(_fd,&st) || !S_ISREG(st.st_mode) || st.st_size<0) return nil;
    _device=device;
    _length=st.st_size;
    if (!algorithm) return self;
    _algorithm=algorithm;
    struct { uint64_t tag, size, count; } h;
    if (_length<sizeof(h) || !readRange(_fd,&h,sizeof(h),0) || h.tag!=0xbadc0fee ||
        !h.size || h.size>device.maxBufferLength || !h.count ||
        h.count>(_length-sizeof(h))/sizeof(IOChunk) || h.count>UINT64_MAX/h.size) return nil;
    try { _chunks.resize(h.count); } catch (const std::bad_alloc &) { return nil; }
    const auto bytes=h.count*sizeof(IOChunk);
    if (!readRange(_fd,_chunks.data(),bytes,sizeof(h))) return nil;
    uint64_t next=sizeof(h)+bytes;
    for (const auto &c:_chunks) {
        if (c.encoded>1 || c.offset!=next || !c.size || c.size>h.size || c.size>_length-next ||
            (!c.encoded && c.size!=h.size && &c!=&_chunks.back())) return nil;
        next+=c.size;
    }
    if (next!=_length) return nil;
    _chunkSize=h.size;
    _length=h.count*h.size;
    return self;
}
- (void)dealloc { if (_fd>=0) close(_fd); }
- (MTLIOStatus)load:(void *)dst size:(NSUInteger)n offset:(NSUInteger)offset cancel:(const std::atomic<bool> *)cancel
{
    // A short pread or a bad later chunk must not publish a partial CPU load.
    // Texture and private-buffer uploads already have their own staging storage.
    if (!dst || offset>_length || n>_length-offset || n>PTRDIFF_MAX) return MTLIOStatusError;
    if (!n) return MTLIOStatusComplete;
    std::unique_ptr<uint8_t[]> staged(new(std::nothrow) uint8_t[n]);
    if (!staged || ![self read:staged.get() size:n offset:offset]) return MTLIOStatusError;
    if (cancel->load()) return MTLIOStatusCancelled;
    memcpy(dst,staged.get(),n);
    return MTLIOStatusComplete;
}
- (BOOL)read:(void *)dst size:(NSUInteger)n offset:(NSUInteger)offset
{
    if (!dst || offset>_length || n>_length-offset) return NO;
    if (!_chunkSize) return readRange(_fd,dst,n,offset);
    std::unique_ptr<uint8_t[]> packed,plain;
    auto out=static_cast<uint8_t *>(dst);
    while (n) {
        const auto &c=_chunks[offset/_chunkSize];
        const size_t begin=offset%_chunkSize, count=std::min<size_t>(n,_chunkSize-begin);
        if (c.encoded) {
            if (!packed) {
                packed.reset(new(std::nothrow) uint8_t[_chunkSize]);
                plain.reset(new(std::nothrow) uint8_t[_chunkSize+1]);
            }
            if (!packed || !plain || !readRange(_fd,packed.get(),c.size,c.offset)) return NO;
            const auto len=compression_decode_buffer(plain.get(),_chunkSize+1,packed.get(),c.size,nullptr,_algorithm);
            if (len<begin+count || len>_chunkSize || (len<_chunkSize && &c!=&_chunks.back())) return NO;
            memcpy(out,plain.get()+begin,count);
        } else if (begin+count>c.size || !readRange(_fd,out,count,c.offset+begin)) return NO;
        offset+=count;
        out+=count;
        n-=count;
    }
    return YES;
}
@end

@interface xMetalIOScratchBufferAllocator : NSObject <MTLIOScratchBufferAllocator>
- (instancetype)initWithDevice:(xMetalDevice *)device;
- (void)recycle:(id<MTLBuffer>)buffer;
@end

@interface xMetalIOScratchBuffer : NSObject <MTLIOScratchBuffer>
@property(nonatomic,strong) id<MTLBuffer> buffer;
@property(nonatomic,strong) xMetalIOScratchBufferAllocator *owner;
@end
@implementation xMetalIOScratchBuffer
- (void)dealloc { [_owner recycle:_buffer]; }
@end

@implementation xMetalIOScratchBufferAllocator {
    xMetalDevice *_device;
    id<MTLBuffer> _spare;
}
- (instancetype)initWithDevice:(xMetalDevice *)device
{
    if ((self=[super init])) _device=device;
    return self;
}
- (id<MTLIOScratchBuffer>)newScratchBufferWithMinimumSize:(NSUInteger)size
{
    if (!size || size>_device.maxBufferLength) return nil;
    auto item=[xMetalIOScratchBuffer new];
    @synchronized (self) {
        if (_spare.length>=size) {
            item.buffer=_spare;
            _spare=nil;
        }
    }
    if (!item.buffer) item.buffer=(id)[_device newBufferWithLength:size options:MTLResourceStorageModeShared];
    if (!item.buffer) return nil;
    item.owner=self;
    return item;
}
- (void)recycle:(id<MTLBuffer>)buffer
{
    if (buffer.length>4*1024*1024) return;
    @synchronized (self) {
        if (buffer.length>_spare.length) _spare=buffer;
    }
}
@end

@interface xMetalIOSlot : NSObject
@property(nonatomic,copy) dispatch_block_t run;
@property(nonatomic) BOOL barrier;
@end
@implementation xMetalIOSlot
@end

@interface xMetalIOCommandQueue : NSObject <MTLIOCommandQueue>
@property(nonatomic,readonly) xMetalDevice *device;
@property(nonatomic,readonly) id<MTLIOScratchBufferAllocator> allocator;
@property(nonatomic,readonly) xMetalCommandQueue *uploads;
@property(nonatomic,readonly) dispatch_queue_t completions;
- (instancetype)initWithDevice:(xMetalDevice *)device descriptor:(MTLIOCommandQueueDescriptor *)d;
- (xMetalIOSlot *)reserve;
- (void)publish:(xMetalIOSlot *)slot work:(dispatch_block_t)work;
@end

@interface xMetalIOCommandBuffer : NSObject <MTLIOCommandBuffer>
- (instancetype)initWithQueue:(xMetalIOCommandQueue *)queue retain:(BOOL)retain;
@end

@implementation xMetalIOCommandQueue {
    uint64_t _traceID;
    NSOperationQueue *_workers;
    NSMutableArray<xMetalIOSlot *> *_slots;
    BOOL _serial;
}
@synthesize label=_label;
- (instancetype)initWithDevice:(xMetalDevice *)device descriptor:(MTLIOCommandQueueDescriptor *)d
{
    if (!(self=[super init])) return nil;
    _traceID=xMetalNextTraceObjectID();
    if (!d || d.type<0 || d.type>MTLIOCommandQueueTypeSerial ||
        d.priority<0 || d.priority>MTLIOPriorityLow || d.maxCommandBufferCount>NSIntegerMax) return nil;
    _device=device;
    _allocator=d.scratchBufferAllocator ?: [[xMetalIOScratchBufferAllocator alloc] initWithDevice:device];
    _uploads=[device newCommandQueue];
    if (!_uploads) return nil;
    _slots=[NSMutableArray array];
    _completions=dispatch_queue_create("org.unixnu.xMetal.io.completed",serialQueueAttr());
    _workers=[NSOperationQueue new];
    _workers.qualityOfService=d.priority==MTLIOPriorityHigh ? NSQualityOfServiceUserInitiated :
        d.priority==MTLIOPriorityLow ? NSQualityOfServiceUtility : NSQualityOfServiceDefault;
    const NSUInteger count=d.maxCommandBufferCount ?: 64;
    _serial=d.type==MTLIOCommandQueueTypeSerial;
    _workers.maxConcurrentOperationCount=_serial ? 1 :
        std::min(count,d.maxCommandsInFlight ?: count);
    return self;
}
- (uint64_t)globalTraceObjectID { return _traceID; }
- (id<MTLIOCommandBuffer>)commandBuffer
{
    return [[xMetalIOCommandBuffer alloc] initWithQueue:self retain:YES];
}
- (id<MTLIOCommandBuffer>)commandBufferWithUnretainedReferences
{
    return [[xMetalIOCommandBuffer alloc] initWithQueue:self retain:NO];
}
- (xMetalIOSlot *)reserve
{
    auto slot=[xMetalIOSlot new];
    @synchronized (self) { [_slots addObject:slot]; }
    return slot;
}
- (void)publish:(xMetalIOSlot *)slot work:(dispatch_block_t)work
{
    @synchronized (self) {
        if (work) slot.run=work;
        else [_slots removeObjectIdenticalTo:slot];
        while (_slots.firstObject.run) {
            auto head=_slots.firstObject;
            if (_serial || head.barrier) [_workers addBarrierBlock:head.run];
            else [_workers addOperationWithBlock:head.run];
            [_slots removeObjectAtIndex:0];
        }
    }
}
- (void)enqueueBarrier
{
    auto slot=[self reserve];
    slot.barrier=YES;
    [self publish:slot work:^{}];
}
@end

@implementation xMetalDevice (FileIO)
- (id<MTLIOCommandQueue>)newIOCommandQueueWithDescriptor:(MTLIOCommandQueueDescriptor *)d error:(NSError **)error
{
    auto queue=[[xMetalIOCommandQueue alloc] initWithDevice:self descriptor:[d copy]];
    if (error) *error=queue ? nil : ioError(MTLIOErrorInternal,@"Invalid Metal IO queue descriptor");
    return queue;
}
- (id<MTLIOFileHandle>)newIOFileHandleWithURL:(NSURL *)url error:(NSError **)error
{
    auto file=[[xMetalIOFileHandle alloc] initWithDevice:self URL:url algorithm:compression_algorithm(0)];
    if (error) *error=file ? nil : ioError(MTLIOErrorURLInvalid,@"Cannot open Metal IO file");
    return file;
}
- (id<MTLIOFileHandle>)newIOFileHandleWithURL:(NSURL *)url compressionMethod:(MTLIOCompressionMethod)m
                                        error:(NSError **)error
{
    auto file=NSUInteger(m)<std::size(ioAlgorithms) ?
        [[xMetalIOFileHandle alloc] initWithDevice:self URL:url algorithm:ioAlgorithms[m]] : nil;
    if (error) *error=file ? nil : ioError(MTLIOErrorURLInvalid,@"Invalid Metal IO compressed file");
    return file;
}
- (id<MTLIOFileHandle>)newIOHandleWithURL:(NSURL *)url error:(NSError **)error
{
    return [self newIOFileHandleWithURL:url error:error];
}
- (id<MTLIOFileHandle>)newIOHandleWithURL:(NSURL *)url compressionMethod:(MTLIOCompressionMethod)m error:(NSError **)error
{
    return [self newIOFileHandleWithURL:url compressionMethod:m error:error];
}
@end

namespace {
using IOAction = MTLIOStatus (^)(id,id);
using IORequest = MTLIOStatus (^)(void);
struct IOReport {
    __weak xMetalBuffer *target;
    NSUInteger offset;
    __strong xMetalBuffer *resolved=nil;
};

bool ioBuffer(xMetalBuffer *b,xMetalDevice *device,NSUInteger offset,NSUInteger n)
{
    return object_getClass(b)==xMetalBuffer.class && b.device==device && b.contents &&
           offset<=b.length && n<=b.length-offset;
}

MTLIOStatus loadImage(xMetalIOCommandQueue *queue,xMetalIOFileHandle *file,NSUInteger at,
                      xMetalTexture *target,NSUInteger slice,NSUInteger level,MTLSize size,
                      NSUInteger pitch,NSUInteger image,MTLOrigin origin,const std::atomic<bool> *cancel)
{
    if (object_getClass(target)!=xMetalTexture.class || target.device!=queue.device ||
        (target.textureType!=MTLTextureType2D && (target.textureType!=MTLTextureType2DArray ||
            target.storageMode!=MTLStorageModeShared)) || target.isFramebufferOnly || target.sampleCount!=1 ||
        level>=target.mipmapLevelCount || slice>=target.arrayLength || origin.z ||
        size.depth!=1 || !size.width || !size.height)
        return MTLIOStatusError;
    const auto w=std::max(NSUInteger(1),target.width>>level), h=std::max(NSUInteger(1),target.height>>level);
    if (origin.x>=w || size.width>w-origin.x || origin.y>=h || size.height>h-origin.y) return MTLIOStatusError;
    const auto block=xmetal::astcBlock(target.pixelFormat);
    auto units=size;
    // The blit encoder takes texel coordinates and performs its own block conversion.
    auto blockOrigin=origin;
    if (block && !blockRegion(block,w,h,blockOrigin,units)) return MTLIOStatusError;
    const auto row=units.width*(block ? 16 : texelSize(target.pixelFormat));
    const auto limit=queue.device.maxBufferLength;
    if (!row || pitch<row || row>limit || units.height-1>(limit-row)/pitch) return MTLIOStatusError;
    const NSUInteger bytes=(units.height-1)*pitch+row;
    if (image && image<bytes) return MTLIOStatusError;
    auto allocator=queue.allocator;
    __attribute__((objc_precise_lifetime)) id<MTLIOScratchBuffer> scratch =
        [allocator newScratchBufferWithMinimumSize:bytes];
    if (!scratch || cancel->load()) return MTLIOStatusCancelled;
    auto b=(xMetalBuffer *)scratch.buffer;
    if (!ioBuffer(b,queue.device,0,bytes) || b.backing==target.backing ||
        ![file read:b.contents size:bytes offset:at]) return MTLIOStatusError;
    auto cmd=[queue.uploads commandBuffer];
    auto enc=[cmd blitCommandEncoder];
    if (!enc) return MTLIOStatusError;
    if (target.storageMode==MTLStorageModePrivate) {
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:target.pixelFormat width:w height:h mipmapped:NO];
        td.storageMode=MTLStorageModeShared;
        td.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
        auto staging=[queue.device newTextureWithDescriptor:td];
        if (!staging || !staging.backing->contents() || block) {
            [enc endEncoding];
            return MTLIOStatusError;
        }
        auto pixel=texelSize(target.pixelFormat);
        auto dest=static_cast<uint8_t *>(staging.backing->contents())+origin.y*staging.bytesPerRow+origin.x*pixel;
        for (NSUInteger y=0;y<size.height;++y)
            memcpy(dest+y*staging.bytesPerRow,static_cast<const uint8_t *>(b.contents)+y*pitch,row);
        [enc copyFromTexture:staging sourceSlice:0 sourceLevel:0 sourceOrigin:origin sourceSize:size
                   toTexture:target destinationSlice:slice destinationLevel:level destinationOrigin:origin];
    } else {
        [enc copyFromBuffer:b sourceOffset:0 sourceBytesPerRow:pitch sourceBytesPerImage:0
                 sourceSize:size toTexture:target destinationSlice:slice destinationLevel:level destinationOrigin:origin];
    }
    [enc endEncoding];
    if (cancel->load()) return MTLIOStatusCancelled;
    [cmd commit];
    [cmd waitUntilCompleted];
    return cmd.status==MTLCommandBufferStatusCompleted ? MTLIOStatusComplete : MTLIOStatusError;
}
}

@implementation xMetalIOCommandBuffer {
    uint64_t _traceID;
    xMetalIOCommandQueue *_queue;
    xMetalIOSlot *_slot;
    NSMutableArray *_retained, *_labels;
    NSMutableArray<IORequest> *_requests;
    NSMutableArray<MTLIOCommandBufferHandler> *_handlers;
    std::vector<IOReport> _reports;
    EventPlan _events;
    dispatch_group_t _done;
    BOOL _committed, _recordError;
    std::atomic<bool> _cancel;
    MTLIOStatus _status;
    NSError *_error;
}
@synthesize label=_label;
- (instancetype)initWithQueue:(xMetalIOCommandQueue *)queue retain:(BOOL)retain
{
    if (!(self=[super init])) return nil;
    _traceID=xMetalNextTraceObjectID();
    _queue=queue;
    _requests=[NSMutableArray array];
    _handlers=[NSMutableArray array];
    if (retain) _retained=[NSMutableArray array];
    _cancel=false;
    _done=dispatch_group_create();
    return self;
}
- (void)dealloc { if (_slot) [_queue publish:_slot work:nil]; }
- (uint64_t)globalTraceObjectID { return _traceID; }
- (MTLIOStatus)status { @synchronized (self) { return _status; } }
- (NSError *)error { @synchronized (self) { return _error; } }
- (void)checkRecording { checkState(!_committed,@"Metal IO command buffer already committed"); }
- (void)record:(id)source target:(id)target action:(IOAction)action
{
    @synchronized (self) {
        [self checkRecording];
        if (source) [_retained addObject:source];
        if (target) [_retained addObject:target];
        __weak id src=source,dst=target;
        const bool needsTarget=target!=nil;
        auto device=_queue.device;
        [_requests addObject:^MTLIOStatus{
            id first=src,second=dst;
            if ((needsTarget && !second) || object_getClass(first)!=xMetalIOFileHandle.class ||
                ((xMetalIOFileHandle *)first).device!=device) return MTLIOStatusError;
            return action(first,second);
        }];
    }
}
- (void)loadBytes:(void *)bytes size:(NSUInteger)n sourceHandle:(id<MTLIOFileHandle>)file
     sourceHandleOffset:(NSUInteger)at
{
    auto cancel=&_cancel;
    [self record:file target:nil action:^MTLIOStatus(id src,id) {
        return [(xMetalIOFileHandle *)src load:bytes size:n offset:at cancel:cancel];
    }];
}
- (void)loadBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset size:(NSUInteger)n
      sourceHandle:(id<MTLIOFileHandle>)file sourceHandleOffset:(NSUInteger)at
{
    auto device=_queue.device;
    auto uploads=_queue.uploads;
    auto cancel=&_cancel;
    [self record:file target:buffer action:^MTLIOStatus(id src,id dst) {
        auto b=(xMetalBuffer *)dst;
        if (object_getClass(b)==xMetalBuffer.class && b.storageMode==MTLStorageModePrivate) {
            if (b.device!=device || offset>b.length || n>b.length-offset || ((offset|n)&3)) return MTLIOStatusError;
            auto staging=[device newBufferWithLength:n options:0];
            if (!staging || ![(xMetalIOFileHandle *)src read:staging.contents size:n offset:at])
                return MTLIOStatusError;
            auto cmd=[uploads commandBuffer];
            auto enc=[cmd blitCommandEncoder];
            if (!enc) return MTLIOStatusError;
            [enc copyFromBuffer:staging sourceOffset:0 toBuffer:b destinationOffset:offset size:n];
            [enc endEncoding];
            if (cancel->load()) return MTLIOStatusCancelled;
            [cmd commit];
            [cmd waitUntilCompleted];
            return cmd.status==MTLCommandBufferStatusCompleted ? MTLIOStatusComplete : MTLIOStatusError;
        }
        if (!ioBuffer(b,device,offset,n)) return MTLIOStatusError;
        return [(xMetalIOFileHandle *)src load:static_cast<uint8_t *>(b.contents)+offset size:n offset:at cancel:cancel];
    }];
}
- (void)loadTexture:(id<MTLTexture>)texture slice:(NSUInteger)slice level:(NSUInteger)level size:(MTLSize)size
  sourceBytesPerRow:(NSUInteger)pitch sourceBytesPerImage:(NSUInteger)image destinationOrigin:(MTLOrigin)origin
       sourceHandle:(id<MTLIOFileHandle>)file sourceHandleOffset:(NSUInteger)at
{
    auto queue=_queue;
    auto cancel=&_cancel;
    [self record:file target:texture action:^MTLIOStatus(id src,id dst) {
        return loadImage(queue,src,at,dst,slice,level,size,pitch,image,origin,cancel);
    }];
}
- (void)copyStatusToBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset
{
    @synchronized (self) {
        [self checkRecording];
        if (buffer) [_retained addObject:buffer];
        try { _reports.push_back({(xMetalBuffer *)buffer,offset}); }
        catch (const std::bad_alloc &) { _recordError=YES; }
    }
}
- (void)recordEvent:(id<MTLSharedEvent>)event value:(uint64_t)value signal:(BOOL)signal
{
    @synchronized (self) {
        [self checkRecording];
        if (![event conformsToProtocol:@protocol(MTLSharedEvent)]) {
            _recordError=YES;
            return;
        }
        [_retained addObject:event];
        try { _events.points.push_back({event,value,_requests.count,0,bool(signal)}); }
        catch (const std::bad_alloc &) { _recordError=YES; }
    }
}
- (void)waitForEvent:(id<MTLSharedEvent>)event value:(uint64_t)value
{
    [self recordEvent:event value:value signal:NO];
}
- (void)signalEvent:(id<MTLSharedEvent>)event value:(uint64_t)value
{
    [self recordEvent:event value:value signal:YES];
}
- (void)addBarrier
{
    // A command buffer runs its requests in order, including the upload fence.
    @synchronized (self) { [self checkRecording]; }
}
- (void)pushDebugGroup:(NSString *)name
{
    @synchronized (self) {
        [self checkRecording];
        if (!_labels) _labels=[NSMutableArray array];
        [_labels addObject:[name copy]];
    }
}
- (void)popDebugGroup
{
    @synchronized (self) {
        [self checkRecording];
        checkState(_labels.count,@"No Metal IO debug group");
        [_labels removeLastObject];
    }
}
- (void)addCompletedHandler:(MTLIOCommandBufferHandler)block
{
    @synchronized (self) {
        [self checkRecording];
        [_handlers addObject:[block copy]];
    }
}
- (void)enqueue
{
    @synchronized (self) {
        [self checkRecording];
        checkState(!_slot,@"Metal IO command buffer already enqueued");
        _slot=[_queue reserve];
    }
}
- (void)commit
{
    @synchronized (self) {
        [self checkRecording];
        _committed=YES;
        dispatch_group_enter(_done);
        auto slot=_slot ?: [_queue reserve];
        _slot=nil;
        // A preceding reserved slot may keep us from running until after
        // a producer has failed. Register waits before publishing this slot.
        if (!_recordError) try {
            for (auto &p:_events.points) if (!p.signal)
                p.wait=SharedEvents::arm(p.event,p.value,false);
        } catch (const std::bad_alloc &) { _recordError=YES; }
        [_queue publish:slot work:^{ @autoreleasepool { [self execute]; } }];
    }
}
- (MTLIOStatus)executeRequests
{
    for (NSUInteger i=0;;) {
        if (_cancel.load()) return MTLIOStatusCancelled;
        const auto *point=_events.boundary();
        if (point && point->operations==i) {
            if (point->signal) {
                if (EventPlan::signal(*point)) return MTLIOStatusError;
            } else {
                const auto &wait=point->wait;
                while (dispatch_group_wait(wait->ready,dispatch_time(DISPATCH_TIME_NOW,50*NSEC_PER_MSEC))) {
                    if (_cancel.load()) return MTLIOStatusCancelled;
                    if (!point->event) return MTLIOStatusError;
                }
                if (!point->event || wait->status.load(std::memory_order_acquire)) return MTLIOStatusError;
            }
            ++_events.next;
            continue;
        }
        if (i==_requests.count) return MTLIOStatusComplete;
        const auto result=_requests[i++]();
        if (result!=MTLIOStatusComplete) return result;
    }
}
- (void)execute
{
    auto result=_recordError ? MTLIOStatusError : MTLIOStatusComplete;
    @try {
        // Pin every valid destination before any request can change data.
        // An expired destination also changes the status reported to its peers.
        for (auto &report:_reports) {
            auto b=report.target;
            if (ioBuffer(b,_queue.device,report.offset,sizeof(result))) report.resolved=b;
            else result=MTLIOStatusError;
        }
        if (result==MTLIOStatusComplete) result=[self executeRequests];
    } @catch (NSException *) { result=MTLIOStatusError; }
    if (result!=MTLIOStatusComplete)
        _events.fail(result==MTLIOStatusCancelled ? kIOReturnAborted : kIOReturnIOError);
    for (auto &report:_reports) if (report.resolved)
        memcpy(static_cast<uint8_t *>(report.resolved.contents)+report.offset,&result,sizeof(result));
    @synchronized (self) {
        if (result==MTLIOStatusError) _error=ioError(MTLIOErrorInternal,@"Metal IO read or upload failed");
        _status=result;
    }
    _requests=nil;
    _reports.clear();
    _events.points.clear();
    dispatch_async(_queue.completions,^{
        @autoreleasepool {
            const auto saved=active;
            active={nullptr,(__bridge const void *)self,Phase::Completed};
            @try {
                for (MTLIOCommandBufferHandler callback in self->_handlers) callback(self);
            } @finally {
                active=saved;
                self->_handlers=nil;
                self->_retained=nil;
                dispatch_group_leave(self->_done);
            }
        }
    });
}
- (void)waitUntilCompleted
{
    @synchronized (self) { checkState(_committed,@"Commit Metal IO commands before waiting"); }
    if (active.command!=(__bridge const void *)self) dispatch_group_wait(_done,DISPATCH_TIME_FOREVER);
}
- (void)tryCancel { _cancel=true; }
@end
