// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "ComputeCapture.hpp"

namespace {
xMetalLibrary *load(xMetalDevice *device,NSString *file, bool variant)
{
    NSMutableData *data=[NSMutableData dataWithContentsOfFile:file];
    CHECK(data.length>1024);
    // A split dispatch_data input and a changed client buffer must be safe.
    auto part=[&](NSUInteger start,NSUInteger size) {
        const uint8_t *p=static_cast<const uint8_t *>(data.bytes)+start;
        return dispatch_data_create(p,size,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    };
    auto bytes=dispatch_data_create_concat(part(0,17),part(17,data.length-17));
    NSError *error=nil;
    xMetalLibrary *lib=[device newLibraryWithData:bytes error:&error];
    CHECK(lib && lib.device==device && !error && lib.functionNames.count==(variant?1:13));
    CHECK(![lib newFunctionWithName:@"missing"]);
    CHECK(![lib newFunctionWithName:@"Increment"]);
    if (variant) return lib;
    CHECK([lib newFunctionWithName:@"passVertex"].functionType==MTLFunctionTypeVertex);
    CHECK([lib newFunctionWithName:@"passFragment"].functionType==MTLFunctionTypeFragment);
    CHECK([lib newFunctionWithName:@"increment"].functionType==MTLFunctionTypeKernel);
    auto bad=[&](dispatch_data_t input) {
        NSError *why=nil;
        CHECK(![device newLibraryWithData:input error:&why]);
        CHECK(why && [why.domain isEqualToString:MTLLibraryErrorDomain]);
    };
    bad(dispatch_data_empty);
    bad(part(0,data.length-1));
    for (NSUInteger i : {NSUInteger(0),NSUInteger(11),NSUInteger(16),data.length-1}) {
        auto *p=static_cast<uint8_t *>(data.mutableBytes);
        p[i]^=1;bad(dispatchBytes(data));p[i]^=1;
    }
    std::memset(data.mutableBytes,0,data.length);
    return lib;
}

xMetalComputePipelineState *pipeline(xMetalDevice *device,xMetalLibrary *lib,NSString *name,bool ok=true)
{
    xMetalFunction *fn=[lib newFunctionWithName:name];
    CHECK(fn && [fn.name isEqualToString:name] && fn.device==lib.device);
    NSError *error=nil;
    xMetalComputePipelineState *state=[device newComputePipelineStateWithFunction:fn error:&error];
    if (ok) {
        if (!state) std::fprintf(stderr,"%s: %s\n",name.UTF8String,error.localizedDescription.UTF8String);
        CHECK(state && !error && state.device==device && state.threadExecutionWidth==64 &&
              state.maxTotalThreadsPerThreadgroup==64 &&
              state.staticThreadgroupMemoryLength==([name isEqualToString:@"reduce"] ? 256u : 0u));
    } else CHECK(!state && error && error.code==MTLLibraryErrorUnsupported);
    return state;
}

void expectBinary(Capture *cap,NSString *dir,NSString *stem)
{
    NSString *file=[dir stringByAppendingPathComponent:[stem stringByAppendingPathExtension:@"bin"]];
    NSData *b=[NSData dataWithContentsOfFile:file];
    CHECK(b.length && b.length % 128 == 0);
    auto *p=static_cast<const uint8_t *>(b.bytes);
    cap->binary.assign(p,p+b.length);
}

void successful(xMetalDevice *device,xMetalComputePipelineState *state, Capture *cap, bool vector)
{
    auto queue=[device newCommandQueue];
    const auto before=cap->host.events.submissions;
    auto cmd=[queue commandBuffer];
    __block unsigned scheduled=0,finished=0;
    [cmd addScheduledHandler:^(xMetalCommandBuffer *c) {
        CHECK(c.submittedFence==before+1 && c.status==MTLCommandBufferStatusScheduled);
        ++scheduled;
    }];
    [cmd addCompletedHandler:^(xMetalCommandBuffer *c) {
        CHECK(scheduled==1 && c.status==MTLCommandBufferStatusCompleted);
        ++finished;
    }];
    @autoreleasepool {
        NSUInteger width=vector?16:4;
        xMetalBuffer *src=[device newBufferWithLength:width*130 options:MTLResourceStorageModeShared];
        xMetalBuffer *dst=[device newBufferWithLength:width*(state.staticThreadgroupMemoryLength ? 3 : 129) options:MTLResourceStorageModeShared];
        CHECK(src && dst);
        auto encoder=[cmd computeCommandEncoder];
        CHECK(encoder.device==device);
        [encoder setComputePipelineState:state];
        [encoder setBuffer:src offset:width*2 atIndex:0];
        [encoder setBuffer:dst offset:width atIndex:1];
        if (before%2) [encoder dispatchThreads:MTLSizeMake(128,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
        else [encoder dispatchThreadgroups:MTLSizeMake(2,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
        [encoder setBuffer:nil offset:0 atIndex:0];
        [encoder setBuffer:nil offset:0 atIndex:1];
        [encoder endEncoding];
        bool raised=false;
        @try { [encoder endEncoding]; } @catch (NSException *e) { raised=true; }
        CHECK(raised);
    }
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(cmd.submittedFence==before+1 && !cmd.error && scheduled==1 && finished==1);
    CHECK(cap->host.events.submissions==before+1 && cap->host.events.waits==before+1);
}

void invalid(xMetalDevice *device,xMetalDevice *peer,xMetalComputePipelineState *state,
             xMetalComputePipelineState *foreign,Capture *wire)
{
    const auto before=wire->host.events.submissions;
    auto queue=[device newCommandQueue];
    auto src=[device newBufferWithLength:512 options:0];
    auto dst=[device newBufferWithLength:512 options:0];
    auto other=[peer newBufferWithLength:512 options:0];
    CHECK(src && dst && other);
    unsigned autoSegmented=0;
    for (unsigned i=0; i<25; ++i) @autoreleasepool {
        const auto subsBefore=wire->host.events.submissions;
        auto cmd=[queue commandBuffer];
        auto blit=[&](){
            auto b=[cmd blitCommandEncoder];
            [b copyFromBuffer:src sourceOffset:0 toBuffer:dst destinationOffset:0 size:4];
            [b endEncoding];
        };
        if (i==13) blit();
        auto encoder=[cmd computeCommandEncoder];
        if (i!=0) [encoder setComputePipelineState:i==1 ? foreign : state];
        [encoder setBuffer:i==2 ? other : src offset:i==3?1:i==4?4:0 atIndex:0];
        if(i!=5) [encoder setBuffer:i==6 ? src : dst offset:i==7?512:0 atIndex:i==8?2:1];
        if(i==9) [encoder setBuffer:nil offset:0 atIndex:0];
        if(i>=19) {
            const uint32_t bytes[128]{};
            const NSUInteger length=i==19?0:i==20?4097:i==21?508:sizeof(bytes);
            [encoder setBytes:bytes length:length atIndex:i==22?31:i==23?1:0];
            if(i==24) [encoder setBufferOffset:2 atIndex:0];
        }
        MTLSize threads=MTLSizeMake(i==10 ? 32 : 64,1,i==11 ? 2 : 1);
        MTLSize groups=MTLSizeMake(i==15 ? 0 : i==16 ? NSUIntegerMax : 2,i==17 ? 2 : 1,1);
        if(i==18) [encoder dispatchThreads:MTLSizeMake(127,1,1) threadsPerThreadgroup:threads];
        else [encoder dispatchThreadgroups:groups threadsPerThreadgroup:threads];
        // A valid first dispatch must not escape a later binding failure.
        if(i==12) {
            [encoder setBuffer:dst offset:4 atIndex:1];
            [encoder dispatchThreadgroups:groups threadsPerThreadgroup:threads];
        }
        [encoder endEncoding];
        if(i==14) blit();
        wire->mixed = (i==13 || i==14);
        [cmd commit];
        [cmd waitUntilCompleted];
        wire->mixed = false;
        if (i==13 || i==14) {
            // Cross-encoder Blit <-> Compute hazards on the same buffer auto-segment cleanly.
            CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence);
            CHECK(wire->host.events.submissions==subsBefore+2);
            ++autoSegmented;
        } else {
            CHECK(cmd.error && cmd.status==MTLCommandBufferStatusError && !cmd.submittedFence);
            CHECK(wire->host.events.submissions==subsBefore);
        }
    }
    CHECK(autoSegmented==2 && wire->host.events.submissions==before+4);
}

void snapshot(xMetalDevice *device,xMetalComputePipelineState *state,Capture *wire)
{
    auto q=[device newCommandQueue];
    auto dst=[device newBufferWithLength:256 options:0];
    for (bool weak:{false,true}) @autoreleasepool {
        auto cmd=weak?[q commandBufferWithUnretainedReferences]:[q commandBuffer];
        @autoreleasepool {
            auto enc=[cmd computeCommandEncoder];
            [enc setComputePipelineState:state];
            uint32_t src[1024];
            std::fill_n(src,1024,0x1234u);
            [enc setBytes:src length:sizeof(src) atIndex:0];
            [enc setBufferOffset:8 atIndex:0];
            auto &upload=wire->host.bos.rbegin()->second;
            std::fill_n(src,1024,0u);
            CHECK(upload.bytes>=4096 && static_cast<uint32_t *>(upload.data)[1023]==0x1234u);
            wire->starts[0]=upload.va+8;
            wire->starts[1]=wire->address(dst.contents);
            wire->words=64;
            [enc setBuffer:dst offset:0 atIndex:1];
            [enc dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
            [enc setBuffer:nil offset:0 atIndex:0];
            [enc endEncoding];
        }
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(!cmd.error && cmd.submittedFence && state.device==device && dst.length==256);
    }
    wire->words=0;
}

void testComputeLimits(NSString *dir)
{
    Events events{},wrong{};
    @autoreleasepool {
        Capture *wire=nullptr,*unused=nullptr;
        auto device=open(events,&wire);
        auto mismatch=open(wrong,&unused,true);
        const auto limits=device.maxThreadsPerThreadgroup;
        CHECK(limits.width==256 && limits.height==32 && limits.depth==1 &&
              device.maxTotalComputeThreadsPerThreadgroup==1024 && device.maxThreadgroupMemoryLength==8192);
        const auto absent=mismatch.maxThreadsPerThreadgroup;
        CHECK(!absent.width && !absent.height && !absent.depth &&
              !mismatch.maxTotalComputeThreadsPerThreadgroup && !mismatch.maxThreadgroupMemoryLength);

        // Device values are per-axis maxima. A pipeline must still reject
        // a combined maximum or a different local size, before any submit.
        NSError *error=nil;
        auto bytes=[NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:@"Groups.metallib"]];
        auto data=dispatchBytes(bytes);
        auto unsupported=[mismatch newLibraryWithData:data error:&error];
        CHECK(unsupported && !error);
        auto function=[unsupported newFunctionWithName:@"orFull"];
        CHECK(function && ![mismatch newComputePipelineStateWithFunction:function error:&error]);
        CHECK(error.code==MTLLibraryErrorUnsupported && !wrong.submissions && !wrong.allocations);
        auto lib=[device newLibraryWithData:data error:&error];
        CHECK(lib && !error);
        auto state=[device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"orFull"] error:&error];
        CHECK(state && !error && state.threadExecutionWidth==64 &&
              state.maxTotalThreadsPerThreadgroup==limits.width &&
              state.staticThreadgroupMemoryLength==1024);
        expectBinary(wire,dir,@"orFull");
        auto queue=[device newCommandQueue];
        auto input=[device newBufferWithLength:limits.width*2*sizeof(uint32_t) options:0];
        auto output=[device newBufferWithLength:2*sizeof(uint32_t) options:0];
        CHECK(input && output && queue);
        for (auto local:{limits, MTLSizeMake(limits.width*2,1,1),
                         MTLSizeMake(limits.width,1,2), MTLSizeMake(limits.width,1,1)}) {
            const bool valid=local.width==256 && local.height==1 && local.depth==1;
            const auto allocations=events.allocations;
            auto cmd=[queue commandBuffer];
            auto ce=[cmd computeCommandEncoder];
            [ce setComputePipelineState:state];
            [ce setBuffer:input offset:0 atIndex:6];
            [ce setBuffer:output offset:0 atIndex:4];
            [ce dispatchThreadgroups:MTLSizeMake(2,1,1) threadsPerThreadgroup:local];
            [ce endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            if (valid)
                CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence==1);
            else
                CHECK(cmd.error && cmd.status==MTLCommandBufferStatusError && !cmd.submittedFence &&
                      events.allocations==allocations && !events.submissions);
        }
        CHECK(events.submissions==1 && events.waits==1);
    }
    std::puts("PASS xMetal per-axis limits, actual 256-thread 1024-byte reduction encoding and invalid configurations");
}

void testLibrary(NSString *dir)
{
    Events e{},e2{};
    @autoreleasepool {
        Capture *wire=nullptr,*wire2=nullptr;
        auto device=open(e,&wire);
        auto other=open(e2,&wire2);
        auto path=[dir stringByAppendingPathComponent:@"matrix.metallib"];
        auto lib=load(device,path,false);
        auto sibling=load(other,path,false);
        auto variant=load(device,[dir stringByAppendingPathComponent:@"increment13.metallib"],true);
        pipeline(other,lib,@"increment",false);
        for(NSString *name in @[@"passVertex",@"passFragment"])
            pipeline(device,lib,name,false);
        for(NSString *name in @[@"copyPixels",@"blendPixels"]) pipeline(device,lib,name);
        auto first=pipeline(device,lib,@"increment");
        invalid(device,other,first,pipeline(other,sibling,@"increment"),wire);
        const auto baseSub=e.submissions;
        for (NSString *name in @[@"increment", @"increment13", @"affine", @"blendBits",
                                   @"selectRange", @"scaleBias", @"swizzle", @"reduce"]) {
            bool alt=[name isEqualToString:@"increment13"];
            auto state=pipeline(device,alt?variant:lib,alt?@"increment":name);
            BorrowedResources::Programs live;
            CHECK([state pinPrograms:live] && live.size()==1);
            CHECK(live.front()->directBuffers==![name isEqualToString:@"reduce"]);
            expectBinary(wire,dir,name);
            successful(device,state,wire,[name isEqualToString:@"swizzle"] || [name isEqualToString:@"scaleBias"]);
        }
        CHECK(e.submissions==baseSub+8 && e.waits==baseSub+8 && !e2.submissions);
        dispatch_apply(12,dispatch_get_global_queue(QOS_CLASS_DEFAULT,0),^(size_t n){
            @autoreleasepool { pipeline(device,lib,n%2 ? @"increment" : @"blendBits"); }
        });
        expectBinary(wire,dir,@"increment");
        snapshot(device,first,wire);
        wire->drop=true;
        auto src=[device newBufferWithLength:256 options:0];
        auto dst=[device newBufferWithLength:256 options:0];
        auto queue=[device newCommandQueue];
        for (int i=0; i<2; ++i) {
            auto cmd=[queue commandBuffer];
            auto enc=[cmd computeCommandEncoder];
            [enc setComputePipelineState:first];
            [enc setBuffer:src offset:0 atIndex:0];
            [enc setBuffer:dst offset:0 atIndex:1];
            [enc dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
            [enc endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.error && cmd.status==MTLCommandBufferStatusError);
            CHECK(cmd.submittedFence==(i==0?baseSub+11u:0u) && e.submissions==baseSub+11 && e.waits==baseSub+11);
        }
    }
    std::puts("PASS 8 A840 pipelines, 2 inline snapshots, 25 invalid batches, concurrent compilation and timeout isolation");
    std::puts("Host transport only. Neither hardware completion nor pixels verified here.");
}
}

int main(int argc,char **argv)
{
    @autoreleasepool {
        if (argc!=2) return 2;
        testComputeLimits([NSString stringWithUTF8String:argv[1]]);
        testLibrary([NSString stringWithUTF8String:argv[1]]);
    }
}
