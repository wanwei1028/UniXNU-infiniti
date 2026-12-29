// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetal.h"
#import "../RecordedWork.hpp"
#import <Metal/MTLIOCompressor.h>
#include "HostChannel.hpp"
#include <array>
#include <unistd.h>

using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

@interface IOScratch : NSObject <MTLIOScratchBuffer,MTLIOScratchBufferAllocator>
@property(nonatomic,strong) id<MTLBuffer> buffer;
@property NSUInteger calls;
@end
@implementation IOScratch
- (id<MTLIOScratchBuffer>)newScratchBufferWithMinimumSize:(NSUInteger)size
{
    ++_calls;
    return _buffer.length>=size ? self : nil;
}
@end

static void finish(id<MTLIOCommandBuffer> cmd,MTLIOStatus status)
{
    [cmd commit];
    [cmd waitUntilCompleted];
    if (cmd.status!=status) NSLog(@"IO status %ld expected %ld %@",cmd.status,status,cmd.error);
    CHECK(cmd.status==status && (cmd.error!=nil)==(status==MTLIOStatusError));
}

static void take(dispatch_semaphore_t semaphore)
{
    CHECK(!dispatch_semaphore_wait(semaphore,dispatch_time(DISPATCH_TIME_NOW,4*NSEC_PER_SEC)));
}

static void orderedCallbacks(id<MTLIOCommandQueue> q,bool barrier)
{
    auto held=dispatch_semaphore_create(0),release=dispatch_semaphore_create(0);
    auto completed=dispatch_semaphore_create(0);
    auto first=[q commandBuffer];
    [first enqueue];
    if (barrier) [q enqueueBarrier];
    auto second=[q commandBuffer];
    [second addCompletedHandler:^(id<MTLIOCommandBuffer>){ dispatch_semaphore_signal(completed); }];
    [second commit];
    [first addCompletedHandler:^(id<MTLIOCommandBuffer> done){
        [done waitUntilCompleted];
        dispatch_semaphore_signal(held);
        take(release);
    }];
    [first commit];
    take(held);
    CHECK(dispatch_semaphore_wait(completed,dispatch_time(DISPATCH_TIME_NOW,50*NSEC_PER_MSEC)));
    dispatch_semaphore_signal(release);
    take(completed);
    [second waitUntilCompleted];
    [first waitUntilCompleted];
}

static void reportLifetime(xMetalDevice *d,id<MTLIOCommandQueue> q)
{
    for (bool retain:{false,true}) {
        auto cmd=retain ? [q commandBuffer] : [q commandBufferWithUnretainedReferences];
        auto other=[d newBufferWithLength:sizeof(MTLIOStatus) options:0];
        [cmd copyStatusToBuffer:(id)other offset:0];
        __weak xMetalBuffer *weak;
        @autoreleasepool {
            auto target=[d newBufferWithLength:sizeof(MTLIOStatus) options:0];
            weak=target;
            [cmd copyStatusToBuffer:(id)target offset:0];
            [cmd addCompletedHandler:^(id<MTLIOCommandBuffer> done){
                CHECK((weak!=nil)==retain);
                if (retain) CHECK(*static_cast<MTLIOStatus *>(weak.contents)==done.status);
            }];
        }
        finish(cmd,retain ? MTLIOStatusComplete : MTLIOStatusError);
        CHECK(*static_cast<MTLIOStatus *>(other.contents)==cmd.status && !weak);
    }
}

static void astcUpload(xMetalDevice *d,id<MTLIOCommandQueue> q,id<MTLIOFileHandle> file,const uint8_t *data)
{
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatASTC_4x4_LDR
        width:63 height:63 mipmapped:NO];
    td.storageMode=MTLStorageModeShared;
    td.usage=MTLTextureUsageShaderRead;
    auto backing=[d newBufferWithLength:4096 options:0];
    auto t=[backing newTextureWithDescriptor:td offset:0 bytesPerRow:256];
    CHECK(t);
    memset(backing.contents,0x33,backing.length);
    auto cmd=[q commandBuffer];
    [cmd loadTexture:(id)t slice:0 level:0 size:MTLSizeMake(8,8,1) sourceBytesPerRow:48
        sourceBytesPerImage:0 destinationOrigin:MTLOriginMake(16,16,0) sourceHandle:file sourceHandleOffset:4100];
    finish(cmd,MTLIOStatusComplete);
    std::array<uint8_t,4096> expected;
    expected.fill(0x33);
    for (unsigned y=0;y<2;++y) memcpy(expected.data()+(4+y)*256+4*16,data+4100+y*48,32);
    CHECK(!memcmp(backing.contents,expected.data(),expected.size()));
    auto edge=[q commandBuffer];
    [edge loadTexture:(id)t slice:0 level:0 size:MTLSizeMake(3,3,1) sourceBytesPerRow:16
        sourceBytesPerImage:0 destinationOrigin:MTLOriginMake(60,60,0) sourceHandle:file sourceHandleOffset:0];
    finish(edge,MTLIOStatusComplete);
    memcpy(expected.data()+4080,data,16);
    CHECK(!memcmp(backing.contents,expected.data(),expected.size()));
}

static void arrayUpload(id<MTLDevice> device,id<MTLIOCommandQueue> queue,id<MTLIOFileHandle> file,
                        const uint8_t *data,bool checkInvalidSlice)
{
    constexpr NSUInteger width=16,height=8,row=width*4,pitch=256,source=4096;
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
        width:width height:height mipmapped:NO];
    td.textureType=MTLTextureType2DArray;
    td.arrayLength=3;
    td.storageMode=MTLStorageModeShared;
    td.usage=MTLTextureUsageShaderRead;
    auto target=[device newTextureWithDescriptor:td];
    CHECK(target && file);
    std::array<uint8_t,row*height> pixels;
    const auto region=MTLRegionMake2D(0,0,width,height);
    for (NSUInteger slice=0;slice<td.arrayLength;++slice) {
        pixels.fill(0x30+slice);
        [target replaceRegion:region mipmapLevel:0 slice:slice withBytes:pixels.data()
                  bytesPerRow:row bytesPerImage:pixels.size()];
    }
    auto cmd=[queue commandBuffer];
    [cmd loadTexture:target slice:1 level:0 size:MTLSizeMake(8,4,1) sourceBytesPerRow:pitch
        sourceBytesPerImage:0 destinationOrigin:MTLOriginMake(3,2,0) sourceHandle:file sourceHandleOffset:source];
    finish(cmd,MTLIOStatusComplete);
    if (checkInvalidSlice) {
        auto invalid=[queue commandBuffer];
        [invalid loadTexture:target slice:td.arrayLength level:0 size:MTLSizeMake(8,4,1) sourceBytesPerRow:pitch
            sourceBytesPerImage:0 destinationOrigin:MTLOriginMake(3,2,0) sourceHandle:file sourceHandleOffset:source];
        finish(invalid,MTLIOStatusError);
    }
    for (NSUInteger slice=0;slice<td.arrayLength;++slice) {
        [target getBytes:pixels.data() bytesPerRow:row bytesPerImage:pixels.size()
              fromRegion:region mipmapLevel:0 slice:slice];
        for (NSUInteger y=0;y<height;++y)
            for (NSUInteger x=0;x<row;++x)
                CHECK(pixels[y*row+x]==(slice==1 && y>=2 && y<6 && x>=12 && x<44 ?
                      data[source+(y-2)*pitch+x-12] : 0x30+slice));
    }
}

static void failedRead(xMetalDevice *d,id<MTLIOCommandQueue> q,id<MTLIOFileHandle> file,NSUInteger at)
{
    std::array<uint8_t,32> sentinel,bytes;
    sentinel.fill(0xcd);
    auto b=[d newBufferWithLength:sentinel.size() options:0];
    auto status=[d newBufferWithLength:sizeof(MTLIOStatus) options:0];
    for (bool buffer:{false,true}) {
        bytes=sentinel;
        memcpy(b.contents,sentinel.data(),sentinel.size());
        auto cmd=[q commandBuffer];
        if (buffer) [cmd loadBuffer:(id)b offset:4 size:24 sourceHandle:file sourceHandleOffset:at];
        else [cmd loadBytes:bytes.data()+4 size:24 sourceHandle:file sourceHandleOffset:at];
        [cmd loadBytes:bytes.data() size:1 sourceHandle:file sourceHandleOffset:0];
        [cmd copyStatusToBuffer:(id)status offset:0];
        finish(cmd,MTLIOStatusError);
        CHECK([cmd.error.domain isEqual:MTLIOErrorDomain] && cmd.error.code==MTLIOErrorInternal);
        CHECK(*static_cast<MTLIOStatus *>(status.contents)==MTLIOStatusError);
        CHECK(bytes==sentinel && !memcmp(b.contents,sentinel.data(),sentinel.size()));
    }
}

static void failedSignal(xMetalDevice *d,id<MTLIOCommandQueue> q,id<MTLIOCommandQueue> peer,
                         id<MTLIOFileHandle> file,bool cancel)
{
    auto prefix=[d newSharedEvent],tail=[d newSharedEvent];
    CHECK(prefix && tail);
    auto reserved=[peer commandBuffer];
    [reserved enqueue];
    auto consumer=[peer commandBuffer];
    auto finished=dispatch_semaphore_create(0);
    [consumer waitForEvent:tail value:2];
    [consumer addCompletedHandler:^(id<MTLIOCommandBuffer>){ dispatch_semaphore_signal(finished); }];
    [consumer commit];
    id<MTLCommandBuffer> gpu=(id)[[d newCommandQueue] commandBuffer];
    [gpu encodeWaitForEvent:tail value:3];
    [gpu addCompletedHandler:^(id<MTLCommandBuffer>){ dispatch_semaphore_signal(finished); }];
    [gpu commit];

    auto status=[d newBufferWithLength:sizeof(MTLIOStatus) options:0];
    auto producer=[q commandBuffer];
    uint8_t byte=0;
    [producer signalEvent:prefix value:1];
    if (cancel) [producer waitForEvent:prefix value:2];
    else [producer loadBytes:&byte size:1 sourceHandle:file sourceHandleOffset:NSUIntegerMax];
    [producer loadBytes:&byte size:1 sourceHandle:file sourceHandleOffset:0];
    [producer signalEvent:tail value:3];
    [producer copyStatusToBuffer:(id)status offset:0];
    [producer commit];
    CHECK([prefix waitUntilSignaledValue:1 timeoutMS:3000]);
    if (cancel) [producer tryCancel];
    [producer waitUntilCompleted];
    CHECK(producer.status==(cancel ? MTLIOStatusCancelled : MTLIOStatusError));
    CHECK(*static_cast<MTLIOStatus *>(status.contents)==producer.status && !byte && !tail.signaledValue);
    CHECK(consumer.status==MTLIOStatusPending);
    finish(reserved,MTLIOStatusComplete);
    take(finished);
    take(finished);
    [gpu waitUntilCompleted];
    [consumer waitUntilCompleted];
    CHECK(gpu.status==MTLCommandBufferStatusError && consumer.status==MTLIOStatusError);
    auto retry=[peer commandBuffer];
    [retry waitForEvent:tail value:2];
    [retry commit];
    tail.signaledValue=2;
    [retry waitUntilCompleted];
    CHECK(retry.status==MTLIOStatusComplete);
}

int main(int argc,char **argv)
{
    if (argc!=2) return 2;
    alarm(30);
    Events events{};
    @autoreleasepool {
        std::shared_ptr<Session> session;
        auto wire=std::make_unique<HostChannel>(events);
        wire->allowPrivateBuffers=true;
        CHECK(!Session::open(std::move(wire),session));
        auto d=[[xMetalDevice alloc] initWithSession:std::move(session)];
        auto dir=[NSURL fileURLWithPath:@(argv[1]) isDirectory:YES];
        auto url=[dir URLByAppendingPathComponent:@"data.bin"];
        auto archive=[dir URLByAppendingPathComponent:@"chunks.bin"];
        std::array<uint8_t,10079> data;
        data.fill(0x2a);
        arc4random_buf(data.data()+4096,4096);
        memset(data.data()+8192,0xe6,data.size()-8192);
        CHECK([[NSData dataWithBytes:data.data() length:data.size()] writeToURL:url atomically:YES]);
        NSError *err=nil;
        CHECK(![d newIOFileHandleWithURL:dir error:&err] && err.code==MTLIOErrorURLInvalid);
        CHECK(![d newIOFileHandleWithURL:url compressionMethod:MTLIOCompressionMethodZlib error:&err] && err);
        auto file=[d newIOFileHandleWithURL:url error:&err];
        CHECK(file && !err);
        auto desc=[MTLIOCommandQueueDescriptor new];
        desc.maxCommandBufferCount=2;
        desc.type=MTLIOCommandQueueTypeConcurrent;
        auto scratch=[IOScratch new];
        desc.scratchBufferAllocator=scratch;
        auto q=[d newIOCommandQueueWithDescriptor:desc error:&err];
        CHECK(q && !err);
        auto apple=MTLCreateSystemDefaultDevice();
        auto reference=[apple newIOCommandQueueWithDescriptor:[MTLIOCommandQueueDescriptor new] error:&err];
        CHECK(!apple || (reference && !err));
        for (NSInteger i=0;i<=MTLIOCompressionMethodLZBitmap;++i) @autoreleasepool {
            auto method=MTLIOCompressionMethod(i);
            auto c=MTLIOCreateCompressionContext(archive.fileSystemRepresentation,method,4096);
            CHECK(c);
            MTLIOCompressionContextAppendData(c,data.data(),data.size());
            CHECK(MTLIOFlushAndDestroyCompressionContext(c)==MTLIOCompressionStatusComplete);
            if (!i) {
                auto raw=[NSMutableData dataWithContentsOfURL:archive];
                CHECK(raw.length>=96);
                auto table=static_cast<uint8_t *>(raw.mutableBytes)+24;
                for (unsigned chunk=0;chunk<3;++chunk) memset(table+24*chunk+1,0xbe,7);
                const auto encoded=table[0];
                table[0]=2;
                CHECK([raw writeToURL:archive atomically:YES]);
                CHECK(![d newIOFileHandleWithURL:archive compressionMethod:method error:&err] && err);
                table[0]=encoded;
                CHECK([raw writeToURL:archive atomically:YES]);
            }
            auto h=[d newIOFileHandleWithURL:archive compressionMethod:method error:&err];
            CHECK(h && !err);
            auto b=[d newBufferWithLength:10112 options:0];
            memset(b.contents,0xcd,b.length);
            __block unsigned callbacks=0;
            auto cmd=[q commandBuffer];
            CHECK(cmd.status==MTLIOStatusPending && !cmd.error);
            [cmd pushDebugGroup:@"compressed"];
            [cmd loadBuffer:(id)b offset:8 size:data.size()-37 sourceHandle:h sourceHandleOffset:37];
            [cmd addBarrier];
            [cmd copyStatusToBuffer:(id)b offset:10080];
            [cmd popDebugGroup];
            [cmd addCompletedHandler:^(id<MTLIOCommandBuffer> done){
                [done waitUntilCompleted];
                CHECK(done.status==MTLIOStatusComplete);
                ++callbacks;
            }];
            h=nil;
            finish(cmd,MTLIOStatusComplete);
            auto bytes=static_cast<uint8_t *>(b.contents);
            MTLIOStatus reported;
            memcpy(&reported,bytes+10080,sizeof(reported));
            CHECK(callbacks==1 && reported==MTLIOStatusComplete && bytes[7]==0xcd && bytes[10088]==0xcd);
            CHECK(!memcmp(bytes+8,data.data()+37,data.size()-37) && bytes[8+data.size()-37]==0xcd);
            if (reference) {
                auto input=[apple newIOFileHandleWithURL:archive compressionMethod:method error:&err];
                auto output=[apple newBufferWithLength:b.length options:0];
                CHECK(input && output && !err);
                memset(output.contents,0xcd,output.length);
                auto native=reference.commandBuffer;
                [native loadBuffer:output offset:8 size:data.size()-37 sourceHandle:input sourceHandleOffset:37];
                [native addBarrier];
                [native copyStatusToBuffer:output offset:10080];
                finish(native,MTLIOStatusComplete);
                CHECK(!memcmp(output.contents,b.contents,b.length));
            }
        }
        if (reference) puts("PASS Metal IO 5 native Apple buffer comparisons including status and padding");
        unsigned char order=0;
        auto first=[q commandBuffer];
        [first enqueue];
        [q enqueueBarrier];
        auto second=[q commandBufferWithUnretainedReferences];
        [second loadBytes:&order size:1 sourceHandle:file sourceHandleOffset:8192];
        [second commit];
        [first loadBytes:&order size:1 sourceHandle:file sourceHandleOffset:0];
        finish(first,MTLIOStatusComplete);
        [second waitUntilCompleted];
        CHECK(order==0xe6 && second.status==MTLIOStatusComplete);
        desc.type=MTLIOCommandQueueTypeSerial;
        auto serial=[d newIOCommandQueueWithDescriptor:desc error:&err];
        CHECK(serial && !err);
        auto prior=[serial commandBuffer];
        [prior enqueue];
        auto last=[serial commandBuffer];
        [last loadBytes:&order size:1 sourceHandle:file sourceHandleOffset:8192];
        [last commit];
        [prior loadBytes:&order size:1 sourceHandle:file sourceHandleOffset:0];
        finish(prior,MTLIOStatusComplete);
        [last waitUntilCompleted];
        CHECK(order==0xe6 && last.status==MTLIOStatusComplete);
        auto missing=[q commandBufferWithUnretainedReferences];
        @autoreleasepool {
            auto tmp=[d newIOFileHandleWithURL:url error:&err];
            [missing loadBytes:&order size:1 sourceHandle:tmp sourceHandleOffset:0];
        }
        finish(missing,MTLIOStatusError);
        CHECK(order==0xe6);
        auto stale=[q commandBuffer];
        [stale loadBytes:&order size:1 sourceHandle:file sourceHandleOffset:NSUIntegerMax];
        finish(stale,MTLIOStatusError);
        auto rejected=[q commandBuffer];
        auto status=[d newBufferWithLength:16 options:0];
        [rejected loadBuffer:(id)status offset:9 size:8 sourceHandle:file sourceHandleOffset:0];
        [rejected copyStatusToBuffer:(id)status offset:0];
        finish(rejected,MTLIOStatusError);
        CHECK(*static_cast<MTLIOStatus *>(status.contents)==MTLIOStatusError);
        auto cancelled=[q commandBuffer];
        [cancelled loadBytes:&order size:1 sourceHandle:file sourceHandleOffset:0];
        [cancelled tryCancel];
        finish(cancelled,MTLIOStatusCancelled);
        CHECK(order==0xe6);
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
            width:32 height:8 mipmapped:NO];
        td.storageMode=MTLStorageModeShared;
        auto t=[d newTextureWithDescriptor:td];
        CHECK(t && t.backing->contents());
        memset(t.backing->contents(),0x33,t.backing->length());
        for (bool provide:{false,true}) {
            if (provide) scratch.buffer=(id)[d newBufferWithLength:512 options:0];
            auto cmd=[q commandBuffer];
            [cmd loadTexture:(id)t slice:0 level:0 size:MTLSizeMake(16,4,1) sourceBytesPerRow:80
                sourceBytesPerImage:320 destinationOrigin:MTLOriginMake(3,2,0) sourceHandle:file sourceHandleOffset:4100];
            finish(cmd,provide?MTLIOStatusComplete:MTLIOStatusCancelled);
        }
        CHECK(scratch.calls==2 && events.submissions==1);
        auto defaults=[d newIOCommandQueueWithDescriptor:[MTLIOCommandQueueDescriptor new] error:&err];
        CHECK(defaults && !err);
        for (unsigned i=0;i<2;++i) @autoreleasepool {
            auto cmd=[defaults commandBuffer];
            [cmd loadTexture:(id)t slice:0 level:0 size:MTLSizeMake(16,4,1) sourceBytesPerRow:80
                sourceBytesPerImage:320 destinationOrigin:MTLOriginMake(3,2,0) sourceHandle:file sourceHandleOffset:4100];
            finish(cmd,MTLIOStatusComplete);
        }
        CHECK(events.submissions==3);
        auto pixels=static_cast<uint8_t *>(t.backing->contents());
        for (NSUInteger y=0;y<t.height;++y)
            for (NSUInteger x=0;x<t.bytesPerRow;++x)
                CHECK(pixels[y*t.bytesPerRow+x]==(y>=2 && y<6 && x>=12 && x<76 ?
                      data[4100+(y-2)*80+x-12] : 0x33));
        auto gpu=[d newBufferWithLength:512 options:MTLResourceStorageModePrivate];
        auto dst=[d newBufferWithLength:512 options:0];
        auto upload=[q commandBuffer];
        [upload loadBuffer:(id)gpu offset:4 size:508 sourceHandle:file sourceHandleOffset:4201];
        finish(upload,MTLIOStatusComplete);
        auto read=[[d newCommandQueue] commandBuffer];
        auto blit=read.blitCommandEncoder;
        [blit copyFromBuffer:gpu sourceOffset:4 toBuffer:dst destinationOffset:0 size:508];
        [blit endEncoding];
        [read commit];
        [read waitUntilCompleted];
        CHECK(!gpu.contents && read.status==MTLCommandBufferStatusCompleted && events.submissions==5 &&
              !memcmp(dst.contents,data.data()+4201,508));
        auto event=[apple newSharedEvent];
        if (event) {
            auto sync=[q commandBuffer];
            [sync waitForEvent:event value:1];
            [sync signalEvent:event value:2];
            [sync commit];
            event.signaledValue=1;
            [sync waitUntilCompleted];
            CHECK(sync.status==MTLIOStatusComplete && event.signaledValue==2);
            puts("PASS Metal IO shared event wait and signal");
        }
        astcUpload(d,defaults,file,data.data());
        if (reference) {
            arrayUpload(apple,reference,[apple newIOFileHandleWithURL:url error:&err],data.data(),false);
            puts("PASS Metal IO native Apple 2D array slice and neighboring pixels");
        }
        arrayUpload((id)d,defaults,file,data.data(),true);
        puts("PASS Metal IO xMetal 2D array slice and neighboring pixels");
        auto partial=[d newIOFileHandleWithURL:archive compressionMethod:MTLIOCompressionMethodLZBitmap error:&err];
        CHECK(partial && !err);
        uint64_t lastChunk;
        [[NSData dataWithContentsOfURL:archive] getBytes:&lastChunk range:NSMakeRange(24+2*24+8,8)];
        CHECK(!truncate(archive.fileSystemRepresentation,lastChunk));
        failedRead(d,q,partial,8192-12);
        auto shorter=[dir URLByAppendingPathComponent:@"short.bin"];
        CHECK([[NSData dataWithBytes:data.data() length:64] writeToURL:shorter atomically:YES]);
        auto truncated=[d newIOFileHandleWithURL:shorter error:&err];
        CHECK(truncated && !err && !truncate(shorter.fileSystemRepresentation,12));
        failedRead(d,q,truncated,0);
        for (bool cancel:{false,true}) failedSignal(d,q,serial,file,cancel);
        orderedCallbacks(serial,false);
        orderedCallbacks(q,true);
        reportLifetime(d,q);
    }
    puts("PASS Metal IO 5 Apple codecs, raw loads, ordering, texture upload, cancellation and errors");
}
