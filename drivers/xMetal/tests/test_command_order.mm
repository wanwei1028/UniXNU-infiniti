// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <dispatch/dispatch.h>
#include <atomic>
#include <array>
#include <vector>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <thread>
#include <mutex>
#if XMETAL_TEST
#import "xMetal.h"
#import "tests/HostChannel.hpp"
using namespace xmetal::driver;
using namespace xmetal::driver::test;
// This build only exercises the injected host transport. The reference
// build below uses the standard Metal framework and no device connector.
@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
namespace xmetal::driver {
IOReturn openDevice(std::shared_ptr<Session>&){std::abort();}
}
using Device=xMetalDevice*;using Queue=xMetalCommandQueue*;
using BufferRef=xMetalBuffer*;using Command=xMetalCommandBuffer*;
static Events events;
static Device device(){
    auto channel=std::make_unique<HostChannel>(events);
    std::shared_ptr<Session> core;
    if(Session::open(std::move(channel),core))std::abort();
    return [[xMetalDevice alloc]initWithSession:std::move(core)];
}
#else
using Device=id<MTLDevice>;using Queue=id<MTLCommandQueue>;
using BufferRef=id<MTLBuffer>;using Command=id<MTLCommandBuffer>;
static Device device(){return MTLCreateSystemDefaultDevice();}
#endif
#define MUST(x) do{if(!(x)){std::fprintf(stderr,"FAIL %d %s\n",__LINE__,#x);std::abort();}}while(0)
struct Log {
    std::mutex m;
    std::vector<int> events;
    void put(int index,int status) {
        std::lock_guard<std::mutex> lock(m);
        events.push_back(10*index+status);
    }
    std::vector<int> copy(){std::lock_guard<std::mutex> lock(m);return events;}
};
static void add(Command c,Log *l,int number){
    [c addScheduledHandler:^(Command cmd){l->put(10*number+1,int(cmd.status));}];
    [c addScheduledHandler:^(Command cmd){l->put(10*number+2,int(cmd.status));}];
    [c addCompletedHandler:^(Command cmd){l->put(10*number+3,int(cmd.status));}];
    [c addCompletedHandler:^(Command cmd){l->put(10*number+4,int(cmd.status));}];
}
static void encode(Command c,BufferRef a,BufferRef b,NSUInteger from,NSUInteger to,NSUInteger count){
    auto e=[c blitCommandEncoder];
    MUST(e && e.device==c.device);
    [e copyFromBuffer:a sourceOffset:from toBuffer:b destinationOffset:to size:count];
    [e endEncoding];
}
static unsigned badSchedules,badCompletions;
static void transfer(Device d,Queue q,unsigned round) {
    Log log;
    std::array<unsigned char,4132> original{};
    for(unsigned i=0;i<original.size();i++)original[i]=uint8_t(113u*i+round*19u);
    auto b=[d newBufferWithLength:original.size() options:MTLResourceStorageModeShared];
    auto dst=[d newBufferWithLength:original.size() options:MTLResourceStorageModeShared];
    MUST(b && dst && dst.length==original.size());
    std::memset(dst.contents,0xa3,dst.length);
    auto first=[q commandBuffer]; auto hole=[q commandBuffer];auto last=[q commandBuffer];
    MUST(first && hole && last && first.retainedReferences && first.commandQueue==q);
    MUST(first.status==MTLCommandBufferStatusNotEnqueued);
    [first enqueue]; [hole enqueue]; [last enqueue];
    MUST(first.status==MTLCommandBufferStatusEnqueued && last.status==MTLCommandBufferStatusEnqueued);
    add(first,&log,1);add(hole,&log,2);add(last,&log,3);
    encode(last,b,dst,8,16,4100);
    [last commit];
    if(round&1){auto e=[hole blitCommandEncoder];[e endEncoding];}
    [hole commit];
    const unsigned before=last.status;
    MUST(before==MTLCommandBufferStatusCommitted);
    __weak BufferRef held=nil;
    __block bool inHandler=false;
    @autoreleasepool {
        auto src=[d newBufferWithBytes:original.data() length:original.size() options:MTLResourceStorageModeShared];
        MUST(src && src.device==d && !std::memcmp(src.contents,original.data(),src.length));
        held=src;
        encode(first,src,b,4,8,4100);
    }
    MUST(held);
    [first addCompletedHandler:^(Command c){inHandler=(c.status==MTLCommandBufferStatusCompleted && held!=nil);}];
    [first commit];
    [last waitUntilScheduled];
    [last waitUntilCompleted];
    [hole waitUntilCompleted];
    [first waitUntilCompleted];
    for(Command c in @[first,hole,last])MUST(c.status==MTLCommandBufferStatusCompleted&&!c.error);
    auto p=static_cast<uint8_t*>(dst.contents);
    for(unsigned i=0;i<dst.length;++i)MUST(p[i]==((i>=16 && i<4116)?original[i-12]:0xa3));
    auto seq=log.copy();
    MUST(seq.size()==12);
    for(int j=1;j<=3;++j){
        unsigned seen=0;
        for(int x:seq)if(x/100==j){
            MUST((x/10)%10==int(++seen));
            MUST(x%10>=int(MTLCommandBufferStatusScheduled)&&x%10<=int(MTLCommandBufferStatusCompleted));
            if(seen>=3)MUST(x%10==int(MTLCommandBufferStatusCompleted));
        }
        MUST(seen==4);
    }
    std::vector<int> scheduled,completed;
    for(int v:seq)((v/10)%10<=2 ? scheduled : completed).push_back(v/100);
    const std::vector<int> expected{1,1,2,2,3,3};
    badSchedules+=scheduled!=expected;
    badCompletions+=completed!=expected;
#if XMETAL_TEST
    // The local driver deliberately retains sources through its callbacks.
    MUST(inHandler);
#endif
    if(round>=2)return;
    std::printf("round=%u committedBeforeEarlier=%u aliveAtCompletion=%u aliveAfterWait=%u order=",round,before,unsigned(inHandler),unsigned(held!=nil));
    for(int x:seq)std::printf("%d,",x);
    std::puts("");
}
static bool take(dispatch_semaphore_t sem,int n=2000){
    return !dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW,int64_t(n)*1000000));
}
static void fire(dispatch_semaphore_t sem){dispatch_semaphore_signal(sem);}
static void barrier(Device d,Queue q,bool scheduled) {
    const auto entered=dispatch_semaphore_create(0),release=dispatch_semaphore_create(0);
    const auto started=dispatch_semaphore_create(0),done=dispatch_semaphore_create(0);
    const auto siblingS=dispatch_semaphore_create(0),siblingC=dispatch_semaphore_create(0);
    auto a=[d newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    auto b=[d newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    MUST(a&&b);std::memset(a.contents,0x65,4096);std::memset(b.contents,0xa2,4096);
    auto first=[q commandBuffer];auto second=[q commandBuffer];
    [first enqueue];[second enqueue];
    encode(first,a,b,0,0,4096);
    void (^hold)(Command)=^(Command c) {
        MUST(c.status>=MTLCommandBufferStatusScheduled);
        fire(entered);MUST(take(release));
    };
    if(scheduled)[first addScheduledHandler:hold];else[first addCompletedHandler:hold];
    [second addScheduledHandler:^(Command c){MUST(c.status>=MTLCommandBufferStatusScheduled);fire(siblingS);}];
    [second addCompletedHandler:^(Command c){MUST(c.status==MTLCommandBufferStatusCompleted);fire(siblingC);}];
    [second commit];
    std::thread submit([&]{@autoreleasepool {[first commit];}});
    MUST(take(entered));
    std::thread waiter([&]{@autoreleasepool {
        fire(started);
        if(scheduled)[first waitUntilScheduled];else [first waitUntilCompleted];
        fire(done);
    }});
    MUST(take(started));
    // Bounded host-only gate checks. Never delay the implementation itself.
    const auto returnedEarly=take(done,2);
    const auto overlapS=take(siblingS,8);
    const auto overlapC=take(siblingC,8);
    fire(release);submit.join();waiter.join();
    [first waitUntilCompleted];[second waitUntilCompleted];
    MUST(!returnedEarly&&take(done)&&!first.error&&!second.error);
    MUST(!std::memcmp(a.contents,b.contents,4096));
    if(!overlapS)MUST(take(siblingS));
    if(!overlapC)MUST(take(siblingC));
    std::printf("held=%s early_wait_return=%d next_scheduled=%d next_completed=%d\n",
        scheduled?"schedule":"completion",returnedEarly,overlapS,overlapC);
#if XMETAL_TEST
    MUST(!overlapC&&(!scheduled||!overlapS));
#endif
}
#if XMETAL_TEST
static void recovery(Device d,Queue q) {
    auto first=[q commandBuffer], bad=[q commandBuffer], last=[q commandBuffer];
    [first enqueue];[bad enqueue];[last enqueue];
    auto src=[d newBufferWithLength:64 options:0];
    auto dst=[d newBufferWithLength:64 options:0];
    std::memset(src.contents,0x79,64);
    encode(bad,src,dst,0,0,3);
    encode(last,src,dst,0,0,64);
    __block unsigned count=0;
    [first addCompletedHandler:^(Command c){MUST(!c.error&&++count==1);[c waitUntilCompleted];[c waitUntilScheduled];}];
    [bad addScheduledHandler:^(Command){MUST(false);}];
    [bad addCompletedHandler:^(Command c){
        MUST(c.status==MTLCommandBufferStatusError && !c.submittedFence);
        MUST(c.error.code==MTLCommandBufferErrorInvalidResource&&++count==2);
        [c waitUntilScheduled];[c waitUntilCompleted];
    }];
    [last addCompletedHandler:^(Command c){
        MUST(!c.error&&++count==3);
        [first waitUntilCompleted];[bad waitUntilCompleted];
        auto temp=[d newBufferWithLength:64 options:0];
        MUST(temp && !std::memcmp(src.contents,dst.contents,64));
    }];
    [last commit];[bad commit];[first commit];
    [last waitUntilCompleted];
    MUST(count==3&&!first.submittedFence&&last.submittedFence);
}
static bool rejects(void (^action)(void)) {
    @try {action();return false;}
    @catch(NSException *e) {return [e.name isEqualToString:NSInternalInconsistencyException];}
}
static void reentry(Device d,Queue q){
    const auto a=dispatch_semaphore_create(0),b=dispatch_semaphore_create(0);
    const auto finished=dispatch_semaphore_create(0);
    auto first=[q commandBuffer],last=[q commandBuffer];
    [first enqueue];[last enqueue];
    __block bool one=false,two=false;
    [first addScheduledHandler:^(Command c){
        [c waitUntilScheduled];
        MUST(rejects(^{[c waitUntilCompleted];}));
        MUST(rejects(^{[last waitUntilScheduled];}));
        MUST(rejects(^{[last waitUntilCompleted];}));
        auto temp=[d newBufferWithLength:32 options:0];MUST(temp);
    }];
    [first addCompletedHandler:^(Command c){
        [c waitUntilCompleted];
        MUST(rejects(^{[last waitUntilCompleted];}));
        fire(a);MUST(take(b));
        one=rejects(^{[last waitUntilScheduled];});
    }];
    [last addScheduledHandler:^(Command c){
        [c waitUntilScheduled];fire(b);MUST(take(a));
        two=rejects(^{[first waitUntilCompleted];});
    }];
    [last addCompletedHandler:^(Command c){MUST(!c.error);fire(finished);}];
    [last commit];[first commit];MUST(take(finished));
    [last waitUntilCompleted];MUST(one!=two);
}
static void separate(Device d,Queue q){
    auto other=[d newCommandQueue];MUST(other!=q);
    auto first=[q commandBuffer],second=[other commandBuffer];
    const auto started=dispatch_semaphore_create(0), release=dispatch_semaphore_create(0),outside=dispatch_semaphore_create(0);
    [first addCompletedHandler:^(Command c){MUST(!c.error);fire(started);MUST(take(release));}];
    [second addCompletedHandler:^(Command c){MUST(!c.error);fire(outside);}];
    [first commit];MUST(take(started));[second commit];MUST(take(outside));
    fire(release);[first waitUntilCompleted];[second waitUntilCompleted];
}
#endif
// Check bytes outside the filled range and on both sides of page edges.
// The reference exercises the aligned subset common to macOS and iOS.
static void fillCopies(Device d, Queue q) {
    constexpr NSUInteger bytes = 3 * 4096 + 64;
    for (unsigned n = 0; n < 256; ++n) @autoreleasepool {
        constexpr NSUInteger lengths[] = {4, 8, 4092, 4096, 4100, 8192, 8196, 12288};
        const auto length = lengths[n % 8];
        const NSUInteger offset = 4 + 4 * (n % 5);
        std::array<uint8_t, bytes> left{}, right{};
        left.fill(0xcc);
        right.fill(0x33);
        BufferRef a = [d newBufferWithBytes:left.data() length:bytes options:MTLResourceStorageModeShared];
        BufferRef b = [d newBufferWithBytes:right.data() length:bytes options:MTLResourceStorageModeShared];
        MUST(a && b);
        Command producer = [q commandBuffer], consumer = [q commandBuffer];
        [producer enqueue];
        [consumer enqueue];
        auto blit = [producer blitCommandEncoder];
        MUST([blit respondsToSelector:@selector(fillBuffer:range:value:)]);
        [blit fillBuffer:a range:NSMakeRange(offset, length) value:uint8_t(n)];
        [blit copyFromBuffer:a sourceOffset:offset toBuffer:b destinationOffset:8 size:length];
        [blit fillBuffer:a range:NSMakeRange(offset, 4) value:uint8_t(n ^ 0xff)];
        [blit endEncoding];
        blit = [producer blitCommandEncoder];
        [blit fillBuffer:a range:NSMakeRange(bytes - 4, 4) value:uint8_t(n)];
        [blit endEncoding];
        encode(consumer, a, b, offset, bytes - 4, 4);
        MUST(!std::memcmp(left.data(), a.contents, bytes));
        MUST(!std::memcmp(right.data(), b.contents, bytes));
        [consumer commit];
        [producer commit];
        [consumer waitUntilCompleted];
        [producer waitUntilCompleted];
        MUST(!producer.error && !consumer.error);
        MUST(producer.status == MTLCommandBufferStatusCompleted &&
             consumer.status == MTLCommandBufferStatusCompleted);
#if XMETAL_TEST
        MUST(producer.submittedFence && consumer.submittedFence > producer.submittedFence);
#endif
        std::memset(left.data() + offset, n, length);
        std::memset(right.data() + 8, n, length);
        std::memset(left.data() + offset, n ^ 0xff, 4);
        std::memset(left.data() + bytes - 4, n, 4);
        std::memset(right.data() + bytes - 4, n ^ 0xff, 4);
        MUST(!std::memcmp(left.data(), a.contents, bytes));
        MUST(!std::memcmp(right.data(), b.contents, bytes));
    }
    std::puts("PASS 256 values, deferred aligned fill, page edges, overwrite and dependent copy");
}

int main(){
    @autoreleasepool {
        auto d=device();MUST(d);
        auto q=[d newCommandQueue];MUST(q&&q.device==d);
#if !XMETAL_TEST
        std::printf("Apple Metal device %s\n",d.name.UTF8String);
#endif
        fillCopies(d, q);
        for(unsigned n=0;n<64;++n)@autoreleasepool {transfer(d,q,n);}
        std::printf("64 reverse groups, out-of-order scheduled=%u completed=%u\n",badSchedules,badCompletions);
        std::fflush(stdout);
        barrier(d,q,true);barrier(d,q,false);
#if XMETAL_TEST
        MUST(!badSchedules&&!badCompletions);
        for(unsigned i=0;i<8;++i)@autoreleasepool{recovery(d,q);reentry(d,q);separate(d,q);}
        std::puts("PASS error, recovery, callback reentry, cyclic waits and independent queues");
#endif
        std::puts("PASS reverse commit, empty command buffer, empty encoder, handler gates, source retention and sentinel bytes");
    }
}
