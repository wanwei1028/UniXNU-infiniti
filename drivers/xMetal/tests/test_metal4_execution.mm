// SPDX-License-Identifier: BSD-2-Clause-Patent
// Exercise MTL4 API recording through native ICB expansion and PM4 generation.
#import "../xMetal4.h"
#include "../NativeAdrenoFlexABI.hpp"
#import "../xMetalLibrary.h"
#import "../xMetalRender.h"
#import "../RecordedWork.hpp"
#import "../System/FunctionTables.h"
#include "HostChannel.hpp"
#include "A840Compute.hpp"
#include "A840Lookup.hpp"
#include <algorithm>
#include <vector>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (ExecutionTests)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

@interface xMetalRenderPipelineState (LinkedExecution)
- (const xmetal::air::Shader *)fragment;
- (const xmetal::air::Shader *)vertex;
@end

namespace {
struct Trace {
    const xMetalBinary *vertex=nullptr,*fragment=nullptr;
    uint64_t vertexTable=0,fragmentTable=0;
    bool captureCompute=false;
    std::vector<uint8_t> linkedCode;
    struct Pointer {
        uint64_t address;
        uint32_t bytes,reserved;
    };
    static_assert(sizeof(Pointer)==16);
    std::vector<uint64_t> buffers;
    std::vector<std::vector<Pointer>> pointers;
    uint64_t vertices=0,target=0,indices=0;
    uint64_t consumerOutput=0,nextArgument=0;
    unsigned launches=0,copies=0,retired=0,records=0;
    void inspect(HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
        const auto *p=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
        const auto *end=p+ib.bytes/4;
        const auto *body=(size_t(end-p)>=sm8850gpu::context::prefixWords &&
            !std::memcmp(p,sm8850gpu::context::prefix.data(),sm8850gpu::context::commonWords*4))
            ? p+sm8850gpu::context::prefixWords : p;
        auto contains=[&](std::initializer_list<uint32_t> words){
            return std::search(body,end,words.begin(),words.end())!=end;
        };
        if (vertices) {
            if (vertex) {
                auto &program=host.program(ib,0xa81b);
                CHECK(vertex->code_bytes && vertex->code_bytes<=program.bytes &&
                      !std::memcmp(program.data,vertex->code,vertex->code_bytes));
                auto table=[&](unsigned reg,uint64_t address) {
                    auto base=std::find(body,end,sm8850gpu::compute::detail::pkt4(reg,2));
                    CHECK(end-base>=3 && address);
                    auto data=host.translate(base[1]|(uint64_t(base[2])<<32),64,1);
                    uint32_t expected[16]{};
                    CHECK(xmetal::a8xx::typedBufferView(expected,address,16,2));
                    CHECK(!std::memcmp(data,expected,sizeof(expected)));
                };
                table(0xa8a8,vertexTable);
                table(0xa9e4,fragmentTable);
            }
            if (fragment) {
                auto &program=host.program(ib,0xa982);
                CHECK(fragment->code_bytes && fragment->code_bytes<=program.bytes &&
                      !std::memcmp(program.data,fragment->code,fragment->code_bytes));
            }
            if (indices) {
                CHECK(contains({0x504,1,3,0,uint32_t(indices),uint32_t(indices>>32),3}));
                CHECK(contains({uint32_t(vertices),uint32_t(vertices>>32)}));
            } else CHECK(contains({0x184,1,3}) && contains({uint32_t(vertices),uint32_t(vertices>>32),96}));
            CHECK(contains({0x30,4,256,uint32_t(target),uint32_t(target>>32),0}));
        } else {
            if (captureCompute) {
                auto &program=host.program(ib,0xa9b3);
                auto *code=static_cast<const uint8_t *>(program.data);
                CHECK(program.bytes);
                if (linkedCode.empty()) linkedCode.assign(code,code+program.bytes);
                else CHECK(linkedCode.size()==program.bytes && !std::memcmp(linkedCode.data(),code,program.bytes));
            }
            using namespace sm8850gpu::compute::detail;
            auto base=std::find(body,end,pkt4(0xa9f8,2));
            auto count=buffers.size()+pointers.size();
            CHECK(end-base>=3 && contains({pkt4(0xaa00,1),uint32_t(count)}));
            CHECK(contains({sm8850gpu::pkt7(0x33,4),0,1,1,1}));
            auto table=base[1]|(uint64_t(base[2])<<32);
            auto d=reinterpret_cast<const uint32_t *>(host.translate(table,64*count,1));
            for (auto address:buffers) {
                CHECK((d[0]|(uint64_t(d[1]&0x1ffffu)<<32))==address && d[2]);
                d+=16;
            }
            for (const auto &expected:pointers) {
                const auto at=d[0]|(uint64_t(d[1]&0x1ffffu)<<32);
                const auto bytes=expected.size()*sizeof(Pointer);
                // Only a private, GPU-read-only table of bounded records may
                // be exposed in these slots. Check every address and length.
                CHECK(d[2] && !std::memcmp(host.translate(at,bytes,1),expected.data(),bytes));
                records+=expected.size();
                d+=16;
            }
            if (consumerOutput) {
                // Model only the producer's three result words at fence
                // retirement, after checking both native buffer descriptors.
                CHECK(host.batch.buffer_count==1 && buffers.size()==2);
                auto grid=reinterpret_cast<uint32_t *>(host.translate(buffers[1],12,3));
                CHECK(!grid[0] && !grid[1] && !grid[2]);
                std::fill_n(grid,3,1u);
                buffers[1]=consumerOutput;
                consumerOutput=0;
            }
            if (nextArgument) {
                buffers.front()=nextArgument;
                nextArgument=0;
            }
        }
        ++launches;
    }
};

// Heap buffers import coherent pages. The host transport only owns the
// ordinary BOs for code, descriptor tables and command words.
struct Transport final : Channel {
    Events events;
    HostChannel host{events};
    Trace &trace;
    uint64_t next=UINT64_C(1)<<32;
    std::map<uint64_t,uint64_t> pages;
    explicit Transport(Trace &trace):trace(trace) {
        host.params.flags|=NativeAdrenoParamsImportRwCoherent;
        host.device.va_size=256u<<20;
        host.params.max_bo_bytes=32u<<20;
        host.allowBatch=true;
        host.allowPrivateBuffers=true;
    }
    IOReturn map(uint32_t token,void **p,uint64_t *n) override { return host.map(token,p,n); }
    IOReturn unmap(uint32_t token,void *p) override { return host.unmap(token,p); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t m,const void *p,size_t n,void *out,size_t len) override {
        auto read=[&](auto &o){ CHECK(p && n==sizeof(o)); std::memcpy(&o,p,n); };
        auto reply=[&](auto o){ CHECK(out && len==sizeof(o)); std::memcpy(out,&o,len); };
        if (m==NativeAdrenoMethodBoImport) {
            NativeAdrenoAbiBoImport q{}; read(q);
            CHECK(q.address && !(q.address%4096) && q.bytes && !(q.bytes%4096));
            pages[++next]=q.bytes;
            reply(NativeAdrenoAbiBoAllocReply{next});
            return kIOReturnSuccess;
        }
        if (m==NativeAdrenoMethodBoMap) {
            NativeAdrenoAbiBoMap q{}; read(q);
            if (pages.count(q.handle)) {
                CHECK(q.permissions==3 && q.writeback==1 && q.shareability==3 &&
                      q.reserved==xmetal::driver::abi::MapRequireWritableCoherentImport);
                CHECK(q.iova>=host.device.va_start && q.iova+pages.at(q.handle)<=host.device.va_start+host.device.va_size);
                reply(NativeAdrenoAbiBoMapReply{q.iova});
                return kIOReturnSuccess;
            }
        }
        if (m==NativeAdrenoMethodBoFree) {
            NativeAdrenoAbiBoFree q{}; read(q);
            if (pages.erase(q.handle)) return kIOReturnSuccess;
        }
        if (m==NativeAdrenoMethodWaitFence) {
            NativeAdrenoAbiWaitFence q{}; read(q);
            CHECK(host.busy && q.fence==events.submissions && host.batch.buffer_count);
            for (unsigned i=0;i<host.batch.buffer_count;++i) {
                auto &ib=host.batch.buffers[i];
                auto words=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
                if (words[0]==0x70758005) {
                    host.replay(ib);
                    trace.copies+=ib.bytes/28;
                } else trace.inspect(host,ib);
            }
            ++trace.retired;
            ++events.waits;
            host.busy=false;
            return kIOReturnSuccess;
        }
        return host.call(m,p,n,out,len);
    }
};

MTL4LibraryFunctionDescriptor *entry(id<MTLLibrary> library,NSString *name)
{
    auto f=[MTL4LibraryFunctionDescriptor new];
    f.library=library;
    f.name=name;
    return f;
}

id<MTL4BinaryFunction> reopen(id<MTLDevice> device,MTL4LibraryFunctionDescriptor *f)
{
    auto file=[NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString]];
    auto d=[MTL4BinaryFunctionDescriptor new];
    d.functionDescriptor=f;
    NSError *error=nil;
    @autoreleasepool {
        auto sd=[MTL4PipelineDataSetSerializerDescriptor new];
        sd.configuration=MTL4PipelineDataSetSerializerConfigurationCaptureBinaries;
        auto cd=[MTL4CompilerDescriptor new];
        cd.pipelineDataSetSerializer=[device newPipelineDataSetSerializerWithDescriptor:sd];
        auto compiler=[device newCompilerWithDescriptor:cd error:&error];
        CHECK(compiler && !error && [compiler newBinaryFunctionWithDescriptor:d compilerTaskOptions:nil error:&error] && !error);
        CHECK([cd.pipelineDataSetSerializer serializeAsArchiveAndFlushToURL:file error:&error] && !error);
    }
    auto archive=[device newArchiveWithURL:file error:&error];
    CHECK(archive && !error && [NSFileManager.defaultManager removeItemAtURL:file error:&error] && !error);
    auto binary=[archive newBinaryFunctionWithDescriptor:d error:&error];
    CHECK(binary && !error && [binary.name isEqual:f.name] && binary.functionType==MTLFunctionTypeVisible);
    return binary;
}

void checkTable(id<MTLVisibleFunctionTable> table,id<MTLFunctionHandle> expected,id<MTLFunctionHandle> foreign)
{
    CHECK(table && expected && expected.gpuResourceID._impl && expected.device==table.device);
    [table setFunction:expected atIndex:0];
    bool rejected=false;
    @try { [table setFunction:foreign atIndex:0]; } @catch (NSException *) { rejected=true; }
    CHECK(rejected);
    [table setFunction:nil atIndex:0];
}

struct Context {
    Trace trace;
    xMetalDevice *device=nil;
    id<MTL4Compiler> compiler=nil;
    id<MTL4CommandQueue> queue=nil;
    id<MTL4CommandAllocator> allocator=nil;
    id<MTL4ArgumentTable> table=nil;
    id<MTLLibrary> matrix=nil;
    xMetalHeap *heap=nil;
    xMetalBuffer *src=nil,*dst=nil,*other=nil;
    id<MTLLibrary> load(NSString *path) {
        auto bytes=[NSData dataWithContentsOfFile:path];
        CHECK(bytes.length);
        auto data=dispatch_data_create(bytes.bytes,bytes.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        NSError *error=nil;
        auto lib=[device newLibraryWithData:data error:&error];
        CHECK(lib && !error);
        return (id)lib;
    }
    Context(NSString *dir) {
        auto channel=std::make_unique<Transport>(trace);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        device=[[xMetalDevice alloc] initWithSession:std::move(session)];
        queue=[device newMTL4CommandQueue];
        allocator=[device newCommandAllocator];
        NSError *error=nil;
        compiler=[device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&error];
        auto desc=[MTL4ArgumentTableDescriptor new];
        desc.maxBufferBindCount=3;
        desc.initializeBindings=YES;
        desc.supportAttributeStrides=YES;
        table=[device newArgumentTableWithDescriptor:desc error:&error];
        matrix=load([dir stringByAppendingPathComponent:@"matrix.metallib"]);
        auto h=[MTLHeapDescriptor new];
        h.size=256u<<10;
        h.storageMode=MTLStorageModeShared;
        h.hazardTrackingMode=MTLHazardTrackingModeTracked;
        heap=[device newHeapWithDescriptor:h];
        src=allocate();
        dst=allocate();
        other=[device newBufferWithLength:288 options:0];
        CHECK(compiler && queue && allocator && table && heap && src && dst && other && !error);
    }
    xMetalBuffer *allocate() {
        return [heap newBufferWithLength:288 options:MTLResourceStorageModeShared|MTLResourceHazardTrackingModeTracked];
    }
    id<MTLResidencySet> set() {
        NSError *error=nil;
        auto set=[(id<MTLDevice>)device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
        CHECK(set && !error);
        return set;
    }
    id<MTL4CommandBuffer> begin(id<MTLResidencySet> set) {
        auto cmd=[device newCommandBuffer];
        [cmd beginCommandBufferWithAllocator:allocator];
        if (set) [cmd useResidencySet:set];
        return cmd;
    }
    void finish(id<MTL4CommandBuffer> cmd,bool success,unsigned mode,id<MTLResidencySet> otherSet=nil,
                unsigned launches=1) {
        auto before=trace.launches;
        auto retired=trace.retired;
        [cmd endCommandBuffer];
        id<MTL4CommandBuffer> extra=nil;
        if (otherSet) {
            extra=begin(otherSet);
            [extra endCommandBuffer];
        }
        auto ready=dispatch_semaphore_create(0);
        auto options=[MTL4CommitOptions new];
        __block NSError *error=nil;
        [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
            error=feedback.error;
            dispatch_semaphore_signal(ready);
        }];
        __unsafe_unretained id<MTL4CommandBuffer> list[]={cmd,extra};
        [queue commit:list count:extra ? 2 : 1 options:options];
        CHECK(!dispatch_semaphore_wait(ready,dispatch_time(DISPATCH_TIME_NOW,10*NSEC_PER_SEC)));
        if (success==bool(error)) NSLog(@"unexpected result mode %u %@",mode,error);
        CHECK(success==!error && trace.launches==before+(success ? launches : 0));
        if (!success) CHECK(trace.retired==retired);
        [allocator reset];
    }
};

void indirectGrids(Context &c,id<MTLComputePipelineState> state)
{
    auto args=c.allocate();
    auto desc=[MTLIndirectCommandBufferDescriptor new];
    desc.commandTypes=MTLIndirectCommandTypeConcurrentDispatch;
    desc.inheritPipelineState=desc.inheritBuffers=YES;
    auto icb=[(id<MTLDevice>)c.device newIndirectCommandBufferWithDescriptor:desc maxCommandCount:1 options:0];
    CHECK(args && icb);
    const auto one=MTLSizeMake(1,1,1),threads=MTLSizeMake(64,1,1);
    [[icb indirectComputeCommandAtIndex:0] concurrentDispatchThreadgroups:one threadsPerThreadgroup:threads];
    auto set=c.set();
    [set addAllocation:(id)c.heap];
    [set addAllocation:icb];
    [set commit];
    [c.table setAddress:c.src.gpuAddress+16 atIndex:0];
    [c.table setAddress:c.dst.gpuAddress+16 atIndex:1];
    for (unsigned mode=0;mode<8;++mode) @autoreleasepool {
        auto cmd=c.begin(set);
        auto e=[cmd computeCommandEncoder];
        [e setComputePipelineState:state];
        [e setArgumentTable:c.table];
        std::memset(args.contents,0,args.length);
        if (mode==2 || mode==6) [e executeCommandsInBuffer:icb indirectBuffer:args.gpuAddress+48];
        else if (mode==1 || mode==4 || mode==7)
            [e dispatchThreadsWithIndirectBuffer:args.gpuAddress+(mode==4 ? 272 : 16)];
        else [e dispatchThreadgroupsWithIndirectBuffer:(mode==5 ? c.other : args).gpuAddress+(mode==3 ? 2 : 4)
                                threadsPerThreadgroup:threads];
        [e endEncoding];
        // Populate after recording, including the indirect execution range.
        auto data=static_cast<uint8_t *>(args.contents);
        *reinterpret_cast<MTLDispatchThreadgroupsIndirectArguments *>(data+4)={{1,1,1}};
        *reinterpret_cast<MTLDispatchThreadsIndirectArguments *>(data+16)={{64,1,1},{mode==7 ? 0u : 64u,1,1}};
        *reinterpret_cast<MTLIndirectCommandBufferExecutionRange *>(data+48)={0,mode==6 ? 2u : 1u};
        c.finish(cmd,mode<3,mode);
    }
    std::puts("PASS Metal 4 heap-backed threadgroups, threads and ICB ranges, 3 launches and 5 rejections");

    auto input=[c.device newBufferWithLength:32 options:0];
    auto scratch=[c.device newBufferWithLength:32 options:0];
    auto priv=[c.device newBufferWithLength:32 options:MTLResourceStorageModePrivate];
    CHECK(input && scratch && priv && !priv.contents);
    for (id b in @[(id)input,(id)scratch,(id)priv,(id)c.other]) [set addAllocation:b];
    [set commit];
    std::fill_n(static_cast<uint32_t *>(input.contents),3,1u);
    for (unsigned mode=0;mode<5;++mode) @autoreleasepool {
        // A complete upload can be followed through earlier copies. Partial
        // uploads and GPU writers require retiring the producer first.
        auto output=mode==2 || mode==3 ? priv : c.other;
        std::memset(c.other.contents,0,c.other.length);
        const unsigned copies=c.trace.copies,retired=c.trace.retired;
        auto cmd=c.begin(set);
        auto e=[cmd computeCommandEncoder];
        if (mode==0) {
            [e copyFromBuffer:(id)input sourceOffset:0 toBuffer:(id)scratch destinationOffset:8 size:12];
            [e copyFromBuffer:(id)scratch sourceOffset:8 toBuffer:(id)output destinationOffset:16 size:12];
        } else if (mode==1 || mode==2) {
            if (mode==1) std::fill_n(static_cast<uint32_t *>(output.contents)+5,2,1u);
            [e copyFromBuffer:(id)input sourceOffset:0 toBuffer:(id)output destinationOffset:16 size:mode==1 ? 4 : 12];
        } else if (mode==4) {
            c.trace.consumerOutput=c.dst.gpuAddress+16;
            c.trace.buffers[1]=output.gpuAddress+16;
            [c.table setAddress:output.gpuAddress+16 atIndex:1];
            [e setComputePipelineState:state];
            [e setArgumentTable:c.table];
            [e dispatchThreadgroups:one threadsPerThreadgroup:threads];
            [c.table setAddress:c.dst.gpuAddress+16 atIndex:1];
        }
        // The private buffer is populated by a separate submission in mode
        // 2, so the subsequent launch must stage already resident GPU data.
        if (mode!=2) {
            [e setComputePipelineState:state];
            [e setArgumentTable:c.table];
            [e dispatchThreadgroupsWithIndirectBuffer:output.gpuAddress+16 threadsPerThreadgroup:threads];
        }
        [e endEncoding];
        c.finish(cmd,true,mode,nil,mode==2 ? 0 : mode==4 ? 2 : 1);
        CHECK(c.trace.copies==copies+(mode==0 ? 2 : mode==4 ? 0 : 1));
        CHECK(!c.trace.consumerOutput);
        if (mode==1 || mode==3 || mode==4) CHECK(c.trace.retired==retired+2);
    }
    [c.table setAddress:0 atIndex:0];
    [c.table setAddress:0 atIndex:1];
    std::puts("PASS Metal 4 indirect dispatch after chained and partial copies, private staging and simulated GPU producer");
}

void compute(Context &c)
{
    NSError *error=nil;
    auto fixed=[MTL4ArgumentTableDescriptor new];
    fixed.maxBufferBindCount=1;
    auto fixedTable=[c.device newArgumentTableWithDescriptor:fixed error:&error];
    CHECK(fixedTable && !error);
    for (NSUInteger stride:{0u,4096u,32u}) {
        bool rejected=false;
        auto table=stride==32 ? fixedTable : c.table;
        @try { [table setAddress:c.src.gpuAddress attributeStride:stride atIndex:0]; }
        @catch (NSException *e) { rejected=[e.name isEqualToString:NSInvalidArgumentException]; }
        CHECK(rejected);
    }
    auto p=[MTL4ComputePipelineDescriptor new];
    p.computeFunctionDescriptor=entry(c.matrix,@"increment");
    p.requiredThreadsPerThreadgroup=MTLSizeMake(64,1,1);
    p.maxTotalThreadsPerThreadgroup=64;
    auto direct=[c.compiler newComputePipelineStateWithDescriptor:p compilerTaskOptions:nil error:&error];
    p.supportIndirectCommandBuffers=MTL4IndirectCommandBufferSupportStateEnabled;
    auto state=[c.compiler newComputePipelineStateWithDescriptor:p compilerTaskOptions:nil error:&error];
    CHECK(!error && direct && state && state.supportIndirectCommandBuffers && !direct.supportIndirectCommandBuffers);
    c.trace.buffers={c.src.gpuAddress+16,c.dst.gpuAddress+16};
    auto range=[c.device newBufferWithLength:16 options:0];
    *static_cast<MTLIndirectCommandBufferExecutionRange *>(range.contents)={0,1};
    for (unsigned mode=0;mode<13;++mode) @autoreleasepool {
        const bool explicitBindings=mode==3 || mode==9 || mode==10;
        auto desc=[MTLIndirectCommandBufferDescriptor new];
        desc.commandTypes=MTLIndirectCommandTypeConcurrentDispatch;
        desc.inheritPipelineState=desc.inheritBuffers=!explicitBindings;
        desc.maxKernelBufferBindCount=explicitBindings ? 2 : 0;
        auto commands=[(id<MTLDevice>)c.device newIndirectCommandBufferWithDescriptor:desc maxCommandCount:1 options:0];
        CHECK(commands);
        auto dispatch=[commands indirectComputeCommandAtIndex:0];
        if (explicitBindings) {
            [dispatch setComputePipelineState:state];
            [dispatch setKernelBuffer:(id)c.src offset:16 atIndex:0];
            [dispatch setKernelBuffer:(id)c.dst offset:16 atIndex:1];
        }
        [dispatch concurrentDispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
        auto set=c.set();
        if (mode!=7) [set addAllocation:commands];
        if (mode!=10) [set addAllocation:state];
        if (mode!=12) [set addAllocation:(id)range];
        if (mode!=4) [set addAllocation:mode==1 ? (id)c.src : (id)c.heap];
        [set commit];
        if (mode==4) [set addAllocation:(id)c.heap]; // Uncommitted.
        if (mode==1) [c.queue addResidencySet:set];
        auto cmd=c.begin(mode==1 ? nil : set);
        auto e=[cmd computeCommandEncoder];
        if (!explicitBindings) {
            [e setComputePipelineState:mode==8 ? direct : state];
            [c.table setAddress:c.src.gpuAddress+16 atIndex:0];
            [c.table setAddress:mode==6 ? c.other.gpuAddress : c.dst.gpuAddress+(mode==5 ? 288 : 16) atIndex:1];
            [e setArgumentTable:c.table];
        } else if (mode==3) {
            // The command supplies its own buffer slots, so neither the
            // stale encoder address nor its residency can affect execution.
            [c.table setAddress:c.other.gpuAddress atIndex:0];
            [e setArgumentTable:c.table];
        }
        if (mode==0 || mode==4 || mode==5 || mode==6)
            [e dispatchThreads:MTLSizeMake(64,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
        else if (mode==2 || mode>=11)
            [e executeCommandsInBuffer:commands indirectBuffer:range.gpuAddress+(mode==11 ? 12 : 0)];
        else [e executeCommandsInBuffer:commands withRange:NSMakeRange(0,1)];
        [c.table setAddress:0 atIndex:0];
        [c.table setAddress:0 atIndex:1];
        [e endEncoding];
        if (mode==9) [dispatch setKernelBuffer:(id)c.other offset:16 atIndex:1];
        c.finish(cmd,mode<4,mode);
        if (mode==1) [c.queue removeResidencySet:set];
    }
    std::puts("PASS Metal 4 heap and sibling residency, strides, direct and indirect grids, ICB inheritance, late edits, 4 submissions and 12 rejections");
    indirectGrids(c,state);
}

void render(Context &c,id<MTLLibrary> callers,NSString *path)
{
    auto definitions=c.load(path);
    NSError *error=nil;
    auto p=[MTL4RenderPipelineDescriptor new];
    p.vertexFunctionDescriptor=entry(c.matrix,@"passVertex");
    p.fragmentFunctionDescriptor=entry(c.matrix,@"passFragment");
    p.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
    auto v=[MTLVertexDescriptor vertexDescriptor];
    for (unsigned i=0;i<2;++i) {
        v.attributes[i].format=MTLVertexFormatFloat4;
        v.attributes[i].offset=16*i;
        v.attributes[i].bufferIndex=0;
    }
    v.layouts[0].stride=32;
    p.vertexDescriptor=v;
    auto direct=[c.compiler newRenderPipelineStateWithDescriptor:p compilerTaskOptions:nil error:&error];
    p.supportIndirectCommandBuffers=MTL4IndirectCommandBufferSupportStateEnabled;
    auto state=[c.compiler newRenderPipelineStateWithDescriptor:p compilerTaskOptions:nil error:&error];
    CHECK(!error && direct && state && state.supportIndirectCommandBuffers && !direct.supportIndirectCommandBuffers);
    auto links=[MTL4StaticLinkingDescriptor new];
    auto visible=entry(definitions,@"airVisible");
    links.groups=@{@"color":@[visible]};
    p.fragmentFunctionDescriptor=entry(callers,@"groupedColor");
    p.fragmentStaticLinkingDescriptor=links;
    auto grouped=[c.compiler newRenderPipelineStateWithDescriptor:p compilerTaskOptions:nil error:&error];
    if (error) NSLog(@"%@",error);
    CHECK(grouped && !error && [grouped functionHandleWithName:@"airVisible" stage:MTLRenderStageFragment]);
    // Independent library objects force separate linked fragment cache keys.
    auto copy=c.load(path);
    CHECK(copy!=definitions);
    auto binary=reopen((id)c.device,entry(copy,@"airVisible"));
    auto dynamic=[MTL4RenderPipelineDynamicLinkingDescriptor new];
    dynamic.fragmentLinkingDescriptor.binaryLinkedFunctions=@[binary];
    MTL4RenderPipelineDescriptor *d4=[p copy];
    d4.fragmentStaticLinkingDescriptor=[MTL4StaticLinkingDescriptor new];
    auto reject=[&](MTL4RenderPipelineDescriptor *desc) {
        NSError *failure=nil;
        CHECK(![c.compiler newRenderPipelineStateWithDescriptor:desc dynamicLinkingDescriptor:dynamic
                                              compilerTaskOptions:nil error:&failure] && failure);
    };
    reject(p);
    dynamic.vertexLinkingDescriptor.binaryLinkedFunctions=@[binary];
    reject(d4);
    dynamic.vertexLinkingDescriptor.binaryLinkedFunctions=nil;
    dynamic.fragmentLinkingDescriptor.maxCallStackDepth=2;
    reject(d4);
    dynamic.fragmentLinkingDescriptor.maxCallStackDepth=1;
    dynamic.fragmentLinkingDescriptor.binaryLinkedFunctions=(id)@[[NSObject new]];
    reject(d4);
    dynamic.fragmentLinkingDescriptor.binaryLinkedFunctions=@[binary,binary];
    reject(d4);
    dynamic.fragmentLinkingDescriptor.binaryLinkedFunctions=@[binary];
    __block id<MTLRenderPipelineState> fromArchive=nil;
    __block unsigned done=0;
    auto task=[c.compiler newRenderPipelineStateWithDescriptor:d4 dynamicLinkingDescriptor:dynamic
        compilerTaskOptions:nil completionHandler:^(id<MTLRenderPipelineState> result,NSError *failure){
            if (failure) NSLog(@"%@",failure);
            CHECK(result && !failure);
            fromArchive=result;
            ++done;
        }];
    dynamic.fragmentLinkingDescriptor.binaryLinkedFunctions=nil;
    [task waitUntilCompleted];
    CHECK(done==1 && fromArchive && fromArchive.supportIndirectCommandBuffers);
    auto handle=[fromArchive functionHandleWithBinaryFunction:binary stage:MTLRenderStageFragment];
    CHECK(handle && handle==[fromArchive functionHandleWithName:binary.name stage:MTLRenderStageFragment] &&
          [grouped functionHandleWithBinaryFunction:binary stage:MTLRenderStageFragment] &&
          ![fromArchive functionHandleWithBinaryFunction:binary stage:MTLRenderStageVertex] &&
          ![direct functionHandleWithBinaryFunction:binary stage:MTLRenderStageFragment]);
    auto vt=[MTLVisibleFunctionTableDescriptor new];
    vt.functionCount=1;
    checkTable([fromArchive newVisibleFunctionTableWithDescriptor:vt stage:MTLRenderStageFragment],
               handle,[grouped functionHandleWithBinaryFunction:binary stage:MTLRenderStageFragment]);
    const auto &fs=[(xMetalRenderPipelineState *)fromArchive fragment]->binary();
    const auto &reference=[(xMetalRenderPipelineState *)grouped fragment]->binary();
    CHECK(fs.code!=reference.code && fs.code_bytes==reference.code_bytes && !std::memcmp(fs.code,reference.code,fs.code_bytes));
    links.groups=@{@"color":@[p.fragmentFunctionDescriptor]};
    p.fragmentStaticLinkingDescriptor=links;
    CHECK(![c.compiler newRenderPipelineStateWithDescriptor:p compilerTaskOptions:nil error:&error] && error);
    auto d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                      width:64 height:64 mipmapped:NO];
    d.storageMode=MTLStorageModeShared;
    d.usage=MTLTextureUsageRenderTarget;
    auto target=[c.device newTextureWithDescriptor:d];
    CHECK(target);
    auto pass=[MTL4RenderPassDescriptor new];
    pass.colorAttachments[0].texture=(id)target;
    pass.colorAttachments[0].loadAction=MTLLoadActionLoad;
    pass.colorAttachments[0].storeAction=MTLStoreActionStore;
    auto desc=[MTLIndirectCommandBufferDescriptor new];
    desc.commandTypes=MTLIndirectCommandTypeDraw;
    desc.inheritPipelineState=desc.inheritBuffers=YES;
    auto commands=[(id<MTLDevice>)c.device newIndirectCommandBufferWithDescriptor:desc maxCommandCount:1 options:0];
    CHECK(commands);
    [[commands indirectRenderCommandAtIndex:0] drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0
                                             vertexCount:3 instanceCount:1 baseInstance:0];
    c.trace.vertices=c.src.gpuAddress+16;
    c.trace.target=target.backing->gpuAddress();
    const float vertices[]={-1,-1,0,1,1,0,0,1, 3,-1,0,1,1,0,0,1, -1,3,0,1,1,0,0,1};
    std::memcpy(static_cast<uint8_t *>(c.src.contents)+16,vertices,sizeof(vertices));
    for (unsigned mode=0;mode<7;++mode) @autoreleasepool {
        auto set=c.set();
        [set addAllocation:(id)target];
        if (mode!=1) [set addAllocation:commands];
        if (mode!=2) [set addAllocation:(id)c.heap];
        [set commit];
        auto cmd=c.begin(set);
        auto r=[cmd renderCommandEncoderWithDescriptor:pass];
        c.trace.fragment=mode==6 ? &fs : nullptr;
        [r setRenderPipelineState:mode==3 ? direct : mode==5 ? grouped : mode==6 ? fromArchive : state];
        [c.table setAddress:c.trace.vertices atIndex:0];
        [r setArgumentTable:c.table atStages:MTLRenderStageVertex];
        if (mode==4) [c.table setAddress:0 atIndex:0];
        [r executeCommandsInBuffer:commands withRange:NSMakeRange(0,1)];
        [c.table setAddress:0 atIndex:0];
        [r endEncoding];
        c.finish(cmd,!mode || mode>=5,mode);
        c.trace.fragment=nullptr;
    }
    std::puts("PASS Metal 4 inherited ICB, static group and archived fragment binary, 3 submissions and matching PM4 shader bytes");
    auto args=c.allocate();
    auto upload=[c.device newBufferWithLength:16 options:0];
    auto grid=[c.device newBufferWithLength:32 options:0];
    CHECK(args && upload && grid);
    auto set=c.set();
    [set addAllocation:(id)target];
    [set addAllocation:(id)c.heap];
    [set addAllocation:(id)upload];
    [set addAllocation:(id)grid];
    [set addAllocation:commands];
    [set commit];
    auto data=static_cast<uint8_t *>(args.contents);
    const uint16_t indices[]={0xffff,0,1,2};
    std::memcpy(data+64,indices,sizeof(indices));
    for (unsigned mode=0;mode<9;++mode) @autoreleasepool {
        auto cmd=c.begin(set);
        if (mode==3 || mode==8) {
            *static_cast<uint32_t *>(upload.contents)=3;
            *static_cast<MTLDrawPrimitivesIndirectArguments *>(grid.contents)={0,1,0,0};
            auto compute=[cmd computeCommandEncoder];
            [compute copyFromBuffer:(id)upload sourceOffset:0 toBuffer:(id)grid destinationOffset:0 size:4];
            [compute endEncoding];
        }
        auto r=[cmd renderCommandEncoderWithDescriptor:pass];
        [r setRenderPipelineState:grouped];
        [c.table setAddress:c.trace.vertices atIndex:0];
        [r setArgumentTable:c.table atStages:MTLRenderStageVertex];
        c.trace.indices=0;
        std::memset(data,0,64);
        if (mode==1 || mode==6) {
            [r executeCommandsInBuffer:commands indirectBuffer:args.gpuAddress+24];
        } else if (mode==2 || mode==7) {
            c.trace.indices=args.gpuAddress+66;
            [r drawIndexedPrimitives:MTLPrimitiveTypeTriangle indexType:MTLIndexTypeUInt16
                         indexBuffer:args.gpuAddress+64 indexBufferLength:mode==7 ? 6 : sizeof(indices)
                      indirectBuffer:args.gpuAddress+36];
        } else if (mode==3 || mode==8) {
            // A partial upload can retire before the first draw. It cannot
            // force a partial submission in the middle of the render pass.
            if (mode==8) [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [r drawPrimitives:MTLPrimitiveTypeTriangle indirectBuffer:grid.gpuAddress];
        } else {
            auto address=mode==5 ? c.other.gpuAddress : args.gpuAddress+(mode==4 ? 276 : 4);
            [r drawPrimitives:MTLPrimitiveTypeTriangle indirectBuffer:address];
        }
        [r endEncoding];
        *reinterpret_cast<MTLDrawPrimitivesIndirectArguments *>(data+4)={3,1,0,0};
        *reinterpret_cast<MTLIndirectCommandBufferExecutionRange *>(data+24)={0,mode==6 ? 2u : 1u};
        *reinterpret_cast<MTLDrawIndexedPrimitivesIndirectArguments *>(data+36)={3,1,1,0,0};
        c.finish(cmd,mode<4,mode);
    }
    [c.table setAddress:0 atIndex:0];
    c.trace.vertices=0;
    std::puts("PASS Metal 4 indirect triangle, ICB and indexed draws, partial uploads, 4 draws and 5 rejections");
}

void argumentBuffers(Context &c,id<MTLLibrary> lib)
{
    auto root=[c.device newBufferWithLength:64 options:0];
    auto leaf=c.allocate();
    CHECK(root && leaf);
    auto descriptor=[MTLIndirectCommandBufferDescriptor new];
    descriptor.commandTypes=MTLIndirectCommandTypeConcurrentDispatch;
    descriptor.inheritBuffers=descriptor.inheritPipelineState=YES;
    auto icb=[(id<MTLDevice>)c.device newIndirectCommandBufferWithDescriptor:descriptor maxCommandCount:1 options:0];
    CHECK(icb);
    [[icb indirectComputeCommandAtIndex:0] concurrentDispatchThreadgroups:MTLSizeMake(1,1,1)
                                                   threadsPerThreadgroup:MTLSizeMake(16,1,1)];
    for (bool nested:{false,true}) @autoreleasepool {
        auto d=[MTL4ComputePipelineDescriptor new];
        d.computeFunctionDescriptor=entry(lib,nested ? @"nestedBuffers" : @"directBuffers");
        d.supportIndirectCommandBuffers=MTL4IndirectCommandBufferSupportStateEnabled;
        NSError *error=nil;
        auto pipeline=[c.compiler newComputePipelineStateWithDescriptor:d compilerTaskOptions:nil error:&error];
        CHECK(pipeline && !error);
        c.trace.buffers={leaf.gpuAddress+16,c.src.gpuAddress+16,c.dst.gpuAddress+16};
        if (nested) c.trace.buffers.insert(c.trace.buffers.begin(),root.gpuAddress+16);
        for (unsigned mode=0;mode<8;++mode) @autoreleasepool {
            auto set=c.set();
            [set addAllocation:(id)root];
            [set addAllocation:(id)c.heap];
            [set addAllocation:icb];
            [set commit];
            auto cmd=c.begin(set);
            auto e=[cmd computeCommandEncoder];
            [e setComputePipelineState:pipeline];
            [c.table setAddress:c.trace.buffers[0] atIndex:1];
            [e setArgumentTable:c.table];
            if (mode&1) [e executeCommandsInBuffer:icb withRange:NSMakeRange(0,1)];
            else [e dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(16,1,1)];
            [e endEncoding];
            // The table is captured at dispatch. Its pointees can still be
            // populated before submission, including for an inherited ICB.
            [c.table setAddress:0 atIndex:1];
            auto values=static_cast<uint64_t *>(leaf.contents)+2;
            values[0]=c.src.gpuAddress+(mode==2 ? 4 : 16);
            values[1]=mode==3 || mode>=6 ? c.other.gpuAddress : mode==4 ? 0 : c.dst.gpuAddress+16;
            values[2]=16;
            if (nested) static_cast<uint64_t *>(root.contents)[2]=leaf.gpuAddress+(mode==5 ? 272 : 16);
            else if (mode==5) values[0]=c.src.gpuAddress+288;
            // A second command buffer in this commit cannot grant access
            // to the first, including during worker-side ICB expansion.
            id<MTLResidencySet> extra=nil;
            if (mode>=6) {
                extra=c.set();
                [extra addAllocation:(id)c.other];
                [extra commit];
                c.trace.buffers.back()=c.other.gpuAddress;
            }
            c.finish(cmd,mode<2,mode,extra);
        }
    }
    std::puts("PASS Metal 4 direct and nested argument buffers, 4 launches and 12 range, alignment and command residency rejections");
}

void argumentTextures(Context &c,id<MTLLibrary> lib)
{
    auto root=[c.device newBufferWithLength:64 options:0];
    auto d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                      width:16 height:16 mipmapped:NO];
    d.storageMode=MTLStorageModeShared;
    d.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite;
    auto a=[c.device newTextureWithDescriptor:d];
    d.pixelFormat=MTLPixelFormatRGBA16Float;
    auto b=[c.device newTextureWithDescriptor:d];
    d.usage=MTLTextureUsageShaderRead;
    auto readOnly=[c.device newTextureWithDescriptor:d];
    CHECK(root && a && b && readOnly);
    auto desc=[MTLIndirectCommandBufferDescriptor new];
    desc.commandTypes=MTLIndirectCommandTypeConcurrentDispatch;
    desc.inheritBuffers=desc.inheritPipelineState=YES;
    auto icb=[(id<MTLDevice>)c.device newIndirectCommandBufferWithDescriptor:desc maxCommandCount:1 options:0];
    CHECK(icb);
    [[icb indirectComputeCommandAtIndex:0] concurrentDispatchThreadgroups:MTLSizeMake(1,1,1)
                                                   threadsPerThreadgroup:MTLSizeMake(8,8,1)];
    auto p=[MTL4ComputePipelineDescriptor new];
    p.computeFunctionDescriptor=entry(lib,@"rwImages");
    p.supportIndirectCommandBuffers=MTL4IndirectCommandBufferSupportStateEnabled;
    NSError *error=nil;
    auto pipeline=[c.compiler newComputePipelineStateWithDescriptor:p compilerTaskOptions:nil error:&error];
    CHECK(pipeline && !error);
    c.trace.buffers={root.gpuAddress+16,a.backing->gpuAddress(),b.backing->gpuAddress()};
    auto upload=[c.device newBufferWithLength:8 options:0];
    CHECK(upload);
    for (unsigned mode=0;mode<9;++mode) @autoreleasepool {
        auto set=c.set();
        [set addAllocation:icb];
        [set addAllocation:(id)root];
        [set addAllocation:(id)a];
        if (mode!=2 && (mode<6 || mode==8)) [set addAllocation:(id)b];
        if (mode==8) [set addAllocation:(id)upload];
        [set addAllocation:(id)readOnly];
        [set commit];
        auto cmd=c.begin(set);
        auto e=[cmd computeCommandEncoder];
        [e setComputePipelineState:pipeline];
        [c.table setAddress:root.gpuAddress+16 atIndex:2];
        [e setArgumentTable:c.table];
        if (mode==8) [e copyFromBuffer:(id)upload sourceOffset:0 toBuffer:(id)root destinationOffset:16 size:4];
        if ((mode&1) || mode==8) [e executeCommandsInBuffer:icb withRange:NSMakeRange(0,1)];
        else [e dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
        [e endEncoding];
        [c.table setAddress:0 atIndex:2];
        auto ids=static_cast<MTLResourceID *>(root.contents)+2;
        ids[0]=[(id<MTLTexture>)a gpuResourceID];
        ids[1]=[(id<MTLTexture>)(mode==3 ? a : mode==4 ? readOnly : b) gpuResourceID];
        if (mode==5) ids[0]={};
        id<MTLResidencySet> extra=nil;
        if (mode==8) {
            // The first expanded ICB command must observe the producer,
            // even when the execution range itself is a fixed NSRange.
            std::memcpy(upload.contents,ids,8);
            ids[0]._impl^=1u;
        } else if (mode>=6) {
            extra=c.set();
            [extra addAllocation:(id)b];
            [extra commit];
        }
        const auto before=c.trace.retired;
        c.finish(cmd,mode<2 || mode==8,mode,extra);
        if (mode==8) CHECK(c.trace.retired==before+2);
    }
    // A pending argument read in the second command must not cause the
    // already expanded first command to be submitted and then replayed.
    auto second=[c.device newBufferWithLength:64 options:0];
    desc.inheritBuffers=NO;
    desc.maxKernelBufferBindCount=3;
    auto pair=[(id<MTLDevice>)c.device newIndirectCommandBufferWithDescriptor:desc maxCommandCount:2 options:0];
    CHECK(second && pair);
    for (unsigned i=0;i<2;++i) {
        auto op=[pair indirectComputeCommandAtIndex:i];
        [op setKernelBuffer:(id)(i ? second : root) offset:16 atIndex:2];
        [op concurrentDispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
    }
    auto set=c.set();
    for (id item in @[(id)root,(id)second,(id)a,(id)b,(id)upload,pair]) [set addAllocation:item];
    [set commit];
    for (bool partial:{false,true}) {
        std::memcpy(second.contents,root.contents,64);
        c.trace.buffers[0]=root.gpuAddress+16;
        if (!partial) c.trace.nextArgument=second.gpuAddress+16;
        auto cmd=c.begin(set);
        auto e=[cmd computeCommandEncoder];
        [e setComputePipelineState:pipeline];
        if (partial) [e copyFromBuffer:(id)upload sourceOffset:0 toBuffer:(id)second destinationOffset:16 size:4];
        [e executeCommandsInBuffer:pair withRange:NSMakeRange(0,2)];
        [e endEncoding];
        c.finish(cmd,!partial,9+partial,nil,2);
        CHECK(!c.trace.nextArgument);
    }
    std::puts("PASS Metal 4 read-write texture array, staged ICB input and partial replay rejection, 5 launches and 7 rejections");
}

void wideArguments(Context &c,id<MTLLibrary> lib)
{
    const unsigned before=c.trace.records;
    for (bool copy:{false,true}) @autoreleasepool {
        const unsigned count=copy ? 48 : 40, slots=copy ? 96 : 40;
        auto p=[MTL4ComputePipelineDescriptor new];
        p.computeFunctionDescriptor=entry(lib,copy ? @"wideCopy" : @"wideRead");
        p.supportIndirectCommandBuffers=MTL4IndirectCommandBufferSupportStateEnabled;
        NSError *error=nil;
        auto state=[c.compiler newComputePipelineStateWithDescriptor:p compilerTaskOptions:nil error:&error];
        const auto one=MTLSizeMake(1,1,1),threads=MTLSizeMake(count,copy ? 2 : 1,1);
        auto desc=[MTLIndirectCommandBufferDescriptor new];
        desc.commandTypes=MTLIndirectCommandTypeConcurrentDispatch;
        desc.inheritBuffers=desc.inheritPipelineState=YES;
        auto icb=[(id<MTLDevice>)c.device newIndirectCommandBufferWithDescriptor:desc maxCommandCount:1 options:0];
        auto root=[c.device newBufferWithLength:16+8*slots options:0];
        auto upload=[c.device newBufferWithLength:8 options:0];
        CHECK(!error && state && state.supportIndirectCommandBuffers && icb && root && upload);
        [[icb indirectComputeCommandAtIndex:0] concurrentDispatchThreadgroups:one threadsPerThreadgroup:threads];
        c.trace.buffers={root.gpuAddress+16};
        if (!copy) c.trace.buffers.push_back(c.dst.gpuAddress+16);
        c.trace.pointers.clear();
        c.trace.pointers.resize(copy ? 2 : 1);
        xMetalBuffer *leaves[96]{};
        uint64_t addresses[96]{};
        for (unsigned i=0;i<slots;++i) {
            auto b=[c.device newBufferWithLength:256 options:0];
            CHECK(b);
            leaves[i]=b;
            const unsigned offset=16*(i%4+1);
            addresses[i]=b.gpuAddress+offset;
            c.trace.pointers[i/count].push_back({addresses[i],256-offset,0});
        }
        for (unsigned mode=0;mode<8;++mode) @autoreleasepool {
            auto set=c.set();
            [set addAllocation:(id)root];
            [set addAllocation:(id)upload];
            [set addAllocation:icb];
            if (!copy && mode!=4) [set addAllocation:(id)c.dst];
            for (unsigned i=0;i<slots;++i) {
                if ((mode==3 && i==count-1) || (mode==4 && copy && i==slots-1)) continue;
                [set addAllocation:(id)leaves[i]];
            }
            [set commit];
            auto cmd=c.begin(set);
            auto e=[cmd computeCommandEncoder];
            if (mode==2) [e copyFromBuffer:(id)upload sourceOffset:0 toBuffer:(id)root
                        destinationOffset:16+8*(slots-1) size:8];
            [e setComputePipelineState:state];
            [c.table setAddress:root.gpuAddress+(mode==7 ? 32 : 16) atIndex:1];
            if (!copy) [c.table setAddress:c.dst.gpuAddress+16 atIndex:2];
            [e setArgumentTable:c.table];
            if (mode==1 || mode==2 || mode==3 || mode==6)
                [e executeCommandsInBuffer:icb withRange:NSMakeRange(0,1)];
            else [e dispatchThreadgroups:one threadsPerThreadgroup:threads];
            [e endEncoding];
            [c.table setAddress:0 atIndex:1];
            [c.table setAddress:0 atIndex:2];
            auto table=static_cast<uint64_t *>(root.contents)+2;
            std::copy_n(addresses,slots,table);
            if (mode==2) {
                std::memcpy(upload.contents,&table[slots-1],8);
                table[slots-1]=0;
            }
            if (mode==5) table[slots-1]=leaves[slots-1].gpuAddress+256;
            if (mode==6) table[count-1]+=2;
            id<MTLResidencySet> extra=nil;
            if (mode==3 || mode==4) {
                // The missing last input or output belongs only to the next
                // command buffer. Its set must not leak into this expansion.
                extra=c.set();
                [extra addAllocation:(id)(mode==3 ? leaves[count-1] : copy ? leaves[slots-1] : c.dst)];
                [extra commit];
            }
            const auto retired=c.trace.retired;
            c.finish(cmd,mode<3,mode,extra);
            if (mode==2) CHECK(c.trace.retired==retired+2);
        }
    }
    c.trace.pointers.clear();
    CHECK(c.trace.records==before+408);
    std::puts("PASS Metal 4 wideRead(40) and wideCopy(48+48), 6 direct/ICB launches, 408 bounded records and 10 rejections");
}

void runtimeLink(Context &c,NSString *dir)
{
    auto lib=c.load([dir stringByAppendingPathComponent:@"runtime-tables.metallib"]);
    auto a=reopen((id)c.device,entry(lib,@"incrementValue"));
    auto b=reopen((id)c.device,entry(lib,@"scaleValue"));
    NSError *error=nil;
    auto d=[MTL4ComputePipelineDescriptor new];
    d.computeFunctionDescriptor=entry(lib,@"invokeRuntime");
    d.supportBinaryLinking=YES;
    auto root=[c.compiler newComputePipelineStateWithDescriptor:d compilerTaskOptions:nil error:&error];
    if (error) NSLog(@"root %@",error);
    CHECK(root && !error);
    d.computeFunctionDescriptor=nil;
    auto one=[root newComputePipelineStateWithBinaryFunctions:@[a] error:&error];
    CHECK(one && !error && ![root functionHandleWithBinaryFunction:a]);
    auto two=[one newComputePipelineStateWithBinaryFunctions:@[b] error:&error];
    CHECK(two && !error && ![one functionHandleWithBinaryFunction:b]);
    CHECK(![one newComputePipelineStateWithBinaryFunctions:@[a] error:&error] && error);
    CHECK(![root newComputePipelineStateWithBinaryFunctions:(id)@[[NSObject new]] error:&error] && error);
    CHECK(![root newComputePipelineStateWithBinaryFunctions:@[] error:&error] && error);
    auto legacy=[root newComputePipelineStateWithAdditionalBinaryFunctions:
        @[[lib newFunctionWithName:a.name],[lib newFunctionWithName:b.name]] error:&error];
    CHECK(legacy && !error && [legacy functionHandleWithBinaryFunction:b]);
    auto desc=[MTLVisibleFunctionTableDescriptor new];
    desc.functionCount=2;
    auto foreign=[one newVisibleFunctionTableWithDescriptor:desc];
    [foreign setFunction:[one functionHandleWithBinaryFunction:a] atIndex:0];
    auto table=[two newVisibleFunctionTableWithDescriptor:desc];
    [table setFunction:[two functionHandleWithBinaryFunction:b] atIndex:0];
    [table setFunction:[two functionHandleWithBinaryFunction:a] atIndex:1];
    auto storage=xMetalVisibleTableBuffer(table,two,MTLRenderStages(0));
    CHECK(storage && !xMetalVisibleTableBuffer(table,one,MTLRenderStages(0)));
    auto ordinals=static_cast<const uint64_t *>(storage.contents);
    CHECK(ordinals[0]==2 && ordinals[1]==1);
    c.trace.buffers={c.src.gpuAddress,c.dst.gpuAddress,storage.gpuAddress};
    c.trace.captureCompute=true;
    c.trace.linkedCode.clear();
    for (unsigned mode=0;mode<5;++mode) {
        auto set=c.set();
        [set addAllocation:(id)c.heap];
        if (mode!=1) [set addAllocation:mode==2 ? foreign : table];
        [set commit];
        auto cmd=c.begin(set);
        auto e=[cmd computeCommandEncoder];
        [e setComputePipelineState:two];
        [c.table setAddress:c.src.gpuAddress atIndex:0];
        [c.table setAddress:c.dst.gpuAddress atIndex:1];
        if (mode==3) [c.table setAddress:c.src.gpuAddress atIndex:2];
        else [c.table setResource:(mode==2 ? foreign : table).gpuResourceID atBufferIndex:2];
        [e setArgumentTable:c.table];
        [e dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(16,1,1)];
        [e endEncoding];
        if (mode==4) {
            [table setFunction:[two functionHandleWithBinaryFunction:a] atIndex:0];
            [table setFunction:[two functionHandleWithBinaryFunction:b] atIndex:1];
            CHECK(ordinals[0]==1 && ordinals[1]==2);
        }
        c.finish(cmd,mode==0 || mode==4,mode);
    }
    CHECK(!c.trace.linkedCode.empty());
    c.trace.captureCompute=false;
    c.trace.linkedCode.clear();
    [c.table setAddress:0 atIndex:2];
    std::puts("PASS Metal 4 compute runtime append, parent isolation, two live ordinals, late swap and PSO/type/residency checks");
    auto cd=[MTL4RenderPipelineDescriptor new];
    cd.vertexFunctionDescriptor=entry(c.matrix,@"passVertex");
    cd.fragmentFunctionDescriptor=entry(lib,@"shadeRuntime");
    cd.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
    auto vd=[MTLVertexDescriptor vertexDescriptor];
    for (unsigned i=0;i<2;++i) {
        vd.attributes[i].format=MTLVertexFormatFloat4;
        vd.attributes[i].offset=16*i;
        vd.attributes[i].bufferIndex=0;
    }
    vd.layouts[0].stride=32;
    cd.vertexDescriptor=vd;
    cd.supportFragmentBinaryLinking=YES;
    auto seed=[MTL4RenderPipelineDynamicLinkingDescriptor new];
    seed.fragmentLinkingDescriptor.binaryLinkedFunctions=@[a];
    auto p=[c.compiler newRenderPipelineStateWithDescriptor:cd dynamicLinkingDescriptor:seed
                                   compilerTaskOptions:nil error:&error];
    if (error) NSLog(@"seed %@",error);
    CHECK(p && !error);
    cd.vertexFunctionDescriptor=nil;
    seed.fragmentLinkingDescriptor.binaryLinkedFunctions=nil;
    auto more=[MTL4RenderPipelineBinaryFunctionsDescriptor new];
    more.fragmentAdditionalBinaryFunctions=@[b];
    auto state=[p newRenderPipelineStateWithBinaryFunctions:more error:&error];
    if (error) NSLog(@"extend %@",error);
    CHECK(state && !error && [state functionHandleWithBinaryFunction:b stage:MTLRenderStageFragment] &&
          ![p functionHandleWithBinaryFunction:b stage:MTLRenderStageFragment]);
    CHECK(![state newRenderPipelineStateWithBinaryFunctions:more error:&error] && error);
    more.fragmentAdditionalBinaryFunctions=@[reopen((id)c.device,entry(lib,@"differentArity"))];
    CHECK(![p newRenderPipelineStateWithBinaryFunctions:more error:&error] && error);
    more.fragmentAdditionalBinaryFunctions=@[b];
    more.vertexAdditionalBinaryFunctions=@[a];
    CHECK(![p newRenderPipelineStateWithBinaryFunctions:more error:&error] && error);
    auto classic=[MTLRenderPipelineFunctionsDescriptor new];
    classic.fragmentAdditionalBinaryFunctions=@[[lib newFunctionWithName:b.name]];
    auto equivalent=[p newRenderPipelineStateWithAdditionalBinaryFunctions:classic error:&error];
    if (error) NSLog(@"classic %@",error);
    CHECK(equivalent && !error);
    auto fsTable=[state newVisibleFunctionTableWithDescriptor:desc stage:MTLRenderStageFragment];
    [fsTable setFunction:[state functionHandleWithBinaryFunction:a stage:MTLRenderStageFragment] atIndex:0];
    [fsTable setFunction:[state functionHandleWithBinaryFunction:b stage:MTLRenderStageFragment] atIndex:1];
    auto borrowed=[p newVisibleFunctionTableWithDescriptor:desc stage:MTLRenderStageFragment];
    auto targetDesc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                      width:64 height:64 mipmapped:NO];
    targetDesc.storageMode=MTLStorageModeShared;
    targetDesc.usage=MTLTextureUsageRenderTarget;
    auto target=[c.device newTextureWithDescriptor:targetDesc];
    auto pass=[MTL4RenderPassDescriptor new];
    pass.colorAttachments[0].texture=(id)target;
    pass.colorAttachments[0].loadAction=MTLLoadActionLoad;
    pass.colorAttachments[0].storeAction=MTLStoreActionStore;
    c.trace.vertices=c.src.gpuAddress+16;
    c.trace.target=target.backing->gpuAddress();
    const auto &fs=[(xMetalRenderPipelineState *)state fragment]->binary();
    const auto &single=[(xMetalRenderPipelineState *)p fragment]->binary();
    const auto &ref=[(xMetalRenderPipelineState *)equivalent fragment]->binary();
    CHECK(ref.code_bytes==fs.code_bytes && !std::memcmp(ref.code,fs.code,fs.code_bytes));
    CHECK(single.code_bytes!=fs.code_bytes || std::memcmp(single.code,fs.code,fs.code_bytes));
    c.trace.fragment=&ref;
    auto args=[MTL4ArgumentTableDescriptor new];
    args.maxBufferBindCount=3;
    args.initializeBindings=YES;
    auto fragmentArgs=[c.device newArgumentTableWithDescriptor:args error:&error];
    CHECK(fragmentArgs && !error);
    for (unsigned mode=0;mode<4;++mode) {
        auto set=c.set();
        [set addAllocation:(id)c.heap];
        [set addAllocation:(id)target];
        if (mode!=1) [set addAllocation:mode==2 ? borrowed : fsTable];
        [set commit];
        auto cmd=c.begin(set);
        auto r=[cmd renderCommandEncoderWithDescriptor:pass];
        [r setRenderPipelineState:state];
        [c.table setAddress:c.trace.vertices atIndex:0];
        [c.table setAddress:0 atIndex:1];
        [c.table setAddress:0 atIndex:2];
        [r setArgumentTable:c.table atStages:MTLRenderStageVertex];
        [fragmentArgs setAddress:0 atIndex:0];
        if (mode==3) [fragmentArgs setAddress:c.src.gpuAddress atIndex:2];
        else [fragmentArgs setResource:(mode==2 ? borrowed : fsTable).gpuResourceID atBufferIndex:2];
        [r setArgumentTable:fragmentArgs atStages:MTLRenderStageFragment];
        [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [r endEncoding];
        c.finish(cmd,mode==0,mode);
    }
    c.trace.fragment=nullptr;
    c.trace.vertices=0;
    [c.table setAddress:0 atIndex:2];
    std::puts("PASS Metal 4 fragment runtime append, distinct two-target ISA, classic parity and 3 binding rejections");

    // Each stage deliberately uses the same slot and symbol names, in
    // opposite orders. Appending to one must not mutate the other or parent.
    cd.vertexFunctionDescriptor=entry(lib,@"vertexRuntime");
    cd.fragmentFunctionDescriptor=entry(lib,@"pixelRuntime");
    cd.supportVertexBinaryLinking=YES;
    seed.vertexLinkingDescriptor.binaryLinkedFunctions=@[a];
    seed.fragmentLinkingDescriptor.binaryLinkedFunctions=@[b];
    auto create=[&] {
        auto q=[c.compiler newRenderPipelineStateWithDescriptor:cd dynamicLinkingDescriptor:seed
                                           compilerTaskOptions:nil error:&error];
        if (error) NSLog(@"dual-stage seed %@",error);
        CHECK(q && !error);
        return q;
    };
    auto parent=create();
    cd.supportFragmentBinaryLinking=NO;
    auto vsOnly=create();
    cd.vertexFunctionDescriptor=nil;
    seed.vertexLinkingDescriptor.binaryLinkedFunctions=nil;
    more.vertexAdditionalBinaryFunctions=@[b];
    more.fragmentAdditionalBinaryFunctions=@[a];
    auto dual=[parent newRenderPipelineStateWithBinaryFunctions:more error:&error];
    if (error) NSLog(@"dual-stage append %@",error);
    CHECK(dual && !error && ![parent functionHandleWithBinaryFunction:b stage:MTLRenderStageVertex] &&
          ![parent functionHandleWithBinaryFunction:a stage:MTLRenderStageFragment]);
    CHECK(![vsOnly newRenderPipelineStateWithBinaryFunctions:more error:&error] && error);
    CHECK(![dual newRenderPipelineStateWithBinaryFunctions:more error:&error] && error);
    classic.vertexAdditionalBinaryFunctions=@[[lib newFunctionWithName:b.name]];
    classic.fragmentAdditionalBinaryFunctions=@[[lib newFunctionWithName:a.name]];
    auto twin=[parent newRenderPipelineStateWithAdditionalBinaryFunctions:classic error:&error];
    CHECK(twin && !error);
    more.fragmentAdditionalBinaryFunctions=nil;
    auto unchanged=[vsOnly newRenderPipelineStateWithBinaryFunctions:more error:&error];
    CHECK(unchanged && !error && [unchanged functionHandleWithBinaryFunction:b stage:MTLRenderStageFragment] &&
          ![unchanged functionHandleWithBinaryFunction:a stage:MTLRenderStageFragment]);
    auto half=[parent newRenderPipelineStateWithBinaryFunctions:more error:&error];
    CHECK(half && !error);
    more.vertexAdditionalBinaryFunctions=nil;
    more.fragmentAdditionalBinaryFunctions=@[a];
    auto sequential=[half newRenderPipelineStateWithBinaryFunctions:more error:&error];
    CHECK(sequential && !error && [sequential functionHandleWithBinaryFunction:b stage:MTLRenderStageVertex]);
    more.fragmentAdditionalBinaryFunctions=nil;
    CHECK(![parent newRenderPipelineStateWithBinaryFunctions:more error:&error] && error);
    more.vertexAdditionalBinaryFunctions=@[reopen((id)c.device,entry(lib,@"differentArity"))];
    CHECK(![parent newRenderPipelineStateWithBinaryFunctions:more error:&error] && error);
    more.vertexAdditionalBinaryFunctions=@[a];
    CHECK(![parent newRenderPipelineStateWithBinaryFunctions:more error:&error] && error);
    more.vertexAdditionalBinaryFunctions=(id)@[[NSObject new]];
    CHECK(![parent newRenderPipelineStateWithBinaryFunctions:more error:&error] && error);
    auto vs=[dual newVisibleFunctionTableWithDescriptor:desc stage:MTLRenderStageVertex];
    auto fsDual=[dual newVisibleFunctionTableWithDescriptor:desc stage:MTLRenderStageFragment];
    auto otherVS=[twin newVisibleFunctionTableWithDescriptor:desc stage:MTLRenderStageVertex];
    auto va=[dual functionHandleWithBinaryFunction:a stage:MTLRenderStageVertex];
    auto vb=[dual functionHandleWithBinaryFunction:b stage:MTLRenderStageVertex];
    auto fa=[dual functionHandleWithBinaryFunction:a stage:MTLRenderStageFragment];
    auto fb=[dual functionHandleWithBinaryFunction:b stage:MTLRenderStageFragment];
    CHECK(va && vb && fa && fb && va!=fa && vb!=fb);
    checkTable(vs,va,fa);
    checkTable(fsDual,fb,vb);
    checkTable(vs,vb,[twin functionHandleWithBinaryFunction:b stage:MTLRenderStageVertex]);
    auto vo=xMetalVisibleTableBuffer(vs,dual,MTLRenderStageVertex);
    auto fo=xMetalVisibleTableBuffer(fsDual,dual,MTLRenderStageFragment);
    CHECK(vo && fo && vo!=fo && !xMetalVisibleTableBuffer(vs,dual,MTLRenderStageFragment));
    auto match=[&](const xMetalBinary &actual,const xMetalBinary &expected) {
        return actual.code_bytes==expected.code_bytes && actual.code_bytes &&
               !std::memcmp(actual.code,expected.code,actual.code_bytes);
    };
    const auto &vert=[(xMetalRenderPipelineState *)dual vertex]->binary();
    const auto &frag=[(xMetalRenderPipelineState *)dual fragment]->binary();
    CHECK(!match(vert,[(xMetalRenderPipelineState *)parent vertex]->binary()));
    CHECK(!match(frag,[(xMetalRenderPipelineState *)parent fragment]->binary()));
    for (id q in @[twin,sequential]) {
        CHECK(match(vert,[(xMetalRenderPipelineState *)q vertex]->binary()));
        CHECK(match(frag,[(xMetalRenderPipelineState *)q fragment]->binary()));
    }
    c.trace.vertex=&vert;
    c.trace.fragment=&frag;
    c.trace.vertexTable=vo.gpuAddress;
    c.trace.fragmentTable=fo.gpuAddress;
    c.trace.vertices=c.src.gpuAddress+16;
    for (unsigned mode=0;mode<7;++mode) {
        auto set=c.set();
        [set addAllocation:(id)c.heap];
        [set addAllocation:(id)target];
        [set addAllocation:fsDual];
        if (mode!=1) [set addAllocation:mode==2 ? otherVS : vs];
        [set commit];
        auto cmd=c.begin(set);
        auto r=[cmd renderCommandEncoderWithDescriptor:pass];
        [r setRenderPipelineState:dual];
        [c.table setAddress:c.trace.vertices atIndex:0];
        if (mode==3 || mode==4) [c.table setAddress:mode==3 ? vo.gpuAddress : 0 atIndex:2];
        else [c.table setResource:(mode==2 ? otherVS : mode==5 ? fsDual : vs).gpuResourceID atBufferIndex:2];
        [r setArgumentTable:c.table atStages:MTLRenderStageVertex];
        [fragmentArgs setResource:fsDual.gpuResourceID atBufferIndex:2];
        [r setArgumentTable:fragmentArgs atStages:MTLRenderStageFragment];
        [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        [r endEncoding];
        for (unsigned i=0;i<2;++i) {
            [vs setFunction:(i^(mode==6)) ? vb : va atIndex:i];
            [fsDual setFunction:(i^(mode==6)) ? fa : fb atIndex:i];
            auto expected=uint64_t(1+(i^(mode==6)));
            CHECK(static_cast<uint64_t *>(vo.contents)[i]==expected &&
                  static_cast<uint64_t *>(fo.contents)[i]==expected);
        }
        c.finish(cmd,mode==0 || mode==6,mode);
    }
    c.trace.vertex=c.trace.fragment=nullptr;
    c.trace.vertices=c.trace.vertexTable=c.trace.fragmentTable=0;
    [c.table setAddress:0 atIndex:2];
    std::puts("PASS Metal 4 VS+FS append, 2 PM4 draws, distinct ISA and tables, 6 link, 3 handle and 5 binding rejections");
}

void linked(Context &c,NSString *dir,NSString *scene)
{
    auto lib=c.load(scene);
    auto callers=c.load([dir stringByAppendingPathComponent:@"visible-consumers.metallib"]);
    auto first=c.allocate();
    c.trace.buffers={first.gpuAddress,c.src.gpuAddress,c.dst.gpuAddress};
    for (bool hidden:{false,true}) @autoreleasepool {
        auto desc=[MTL4ComputePipelineDescriptor new];
        desc.computeFunctionDescriptor=entry(callers,hidden ? @"insideKernel" : @"distanceKernel");
        auto f=entry(lib,hidden ? @"scn_is_inside_bezier_curve" : @"scn_distance_to_bezier_curve");
        auto links=[MTL4StaticLinkingDescriptor new];
        if (hidden) links.privateFunctionDescriptors=@[f]; else links.functionDescriptors=@[f];
        desc.staticLinkingDescriptor=links;
        NSError *error=nil;
        auto p=[c.compiler newComputePipelineStateWithDescriptor:desc compilerTaskOptions:nil error:&error];
        CHECK(p && !error);
        auto binary=reopen((id)c.device,entry(c.load(scene),f.name));
        CHECK(bool([p functionHandleWithBinaryFunction:binary])==!hidden);
        auto dynamic=[MTL4PipelineStageDynamicLinkingDescriptor new];
        dynamic.binaryLinkedFunctions=@[binary];
        CHECK(![c.compiler newComputePipelineStateWithDescriptor:desc dynamicLinkingDescriptor:dynamic
                                              compilerTaskOptions:nil error:&error] && error);
        MTL4ComputePipelineDescriptor *d4=[desc copy];
        d4.staticLinkingDescriptor=nil;
        auto restored=[c.compiler newComputePipelineStateWithDescriptor:d4 dynamicLinkingDescriptor:dynamic
                                                      compilerTaskOptions:nil error:&error];
        CHECK(restored && !error);
        auto handle=[restored functionHandleWithBinaryFunction:binary];
        CHECK(handle && handle==[restored functionHandleWithName:f.name]);
        auto vt=[MTLVisibleFunctionTableDescriptor new];
        vt.functionCount=1;
        checkTable([restored newVisibleFunctionTableWithDescriptor:vt],handle,
                   [(id<MTLDevice>)c.device functionHandleWithBinaryFunction:binary]);
        c.trace.captureCompute=true;
        c.trace.linkedCode.clear();
        for (id<MTLComputePipelineState> state in @[p,restored]) {
            auto set=c.set();
            [set addAllocation:(id)c.heap];
            [set commit];
            auto cmd=c.begin(set);
            auto e=[cmd computeCommandEncoder];
            [e setComputePipelineState:state];
            for (unsigned i=0;i<3;++i) [c.table setAddress:c.trace.buffers[i] atIndex:i];
            [e setArgumentTable:c.table];
            [e dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(16,1,1)];
            [e endEncoding];
            c.finish(cmd,true,hidden);
        }
        CHECK(!c.trace.linkedCode.empty());
        c.trace.captureCompute=false;
        links.functionDescriptors=@[f,f];
        desc.staticLinkingDescriptor=links;
        CHECK(![c.compiler newComputePipelineStateWithDescriptor:desc compilerTaskOptions:nil error:&error] && error);
        links.functionDescriptors=@[desc.computeFunctionDescriptor];
        desc.staticLinkingDescriptor=links;
        CHECK(![c.compiler newComputePipelineStateWithDescriptor:desc compilerTaskOptions:nil error:&error] && error);
    }
    std::puts("PASS Metal 4 SceneKit static and archived AIR links, 4 launches with matching PM4 program bytes, private handles hidden and 6 rejected links");
}
} // namespace

int main(int argc,char **argv)
{
    CHECK(argc==2 || argc==3);
    @autoreleasepool {
        auto dir=[NSString stringWithUTF8String:argv[1]];
        Context c(dir);
        compute(c);
        auto args=c.load([dir stringByAppendingPathComponent:@"argument-compute.metallib"]);
        render(c,args,[dir stringByAppendingPathComponent:@"render-checks.metallib"]);
        argumentBuffers(c,args);
        argumentTextures(c,args);
        wideArguments(c,c.load([dir stringByAppendingPathComponent:@"wide-arguments.metallib"]));
        runtimeLink(c,dir);
        if (argc==3) linked(c,dir,[NSString stringWithUTF8String:argv[2]]);
    }
}
