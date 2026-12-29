// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../RecordedWork.hpp"
#include "../System/AccelerationBVH.hpp"
#include "HostChannel.hpp"
#include "A840Compute.hpp"
using namespace xmetal::driver;
using namespace xmetal::driver::test;
using namespace xmetal::bvh;

@interface xMetalDevice (AccelerationTests)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

struct RayChannel final : Channel {
    HostChannel host;
    unsigned dispatches=0;
    uint64_t base[3]{};
    uint32_t words[3]{};
    explicit RayChannel(Events &events):host(events) {}
    IOReturn map(uint32_t t,void **p,uint64_t *n) override { return host.map(t,p,n); }
    IOReturn unmap(uint32_t t,void *p) override { return host.unmap(t,p); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t method,const void *in,size_t n,void *out,size_t length) override
    {
        const auto &ib=host.ib;
        if (method!=NativeAdrenoMethodWaitFence || ib.bytes!=sm8850gpu::compute::ibWords*4)
            return host.call(method,in,n,out,length);
        CHECK(host.busy && host.batch.buffer_count==1 && n==sizeof(NativeAdrenoAbiWaitFence));
        CHECK(static_cast<const NativeAdrenoAbiWaitFence *>(in)->fence==host.events.submissions);
        auto &code=host.program(ib,0xa9b3);
        const auto *isa=static_cast<const uint32_t *>(code.data);
        bool ray=false,slots=false;
        for (size_t k=0;k+1<code.bytes/4;k+=2)
            ray|=(isa[k]&1) && isa[k+1]>>29==6 && ((isa[k+1]>>22)&31)==14;
        const auto *cmd=(const uint32_t *)host.bo(ib.handle).data;
        for (size_t k=sm8850gpu::context::prefixWords;k+2<ib.bytes/4;++k) {
            if (cmd[k]!=sm8850gpu::compute::detail::pkt4(0xa9f8,2)) continue;
            auto table=cmd[k+1]|uint64_t(cmd[k+2])<<32;
            auto *row=(const uint32_t *)host.translate(table,192,1);
            for (unsigned i=0;i<3;++i,row+=16) {
                CHECK((row[0]|uint64_t(row[1]&0x1ffffu)<<32)==base[i]);
                CHECK(row[2]==words[i]);
            }
            CHECK(cmd[k+3]==sm8850gpu::compute::detail::pkt4(0xaa00,1) && cmd[k+4]==3);
            slots=true;
        }
        CHECK(ray && slots);
        ++dispatches;
        ++host.events.waits;
        host.busy=false;
        return kIOReturnSuccess;
    }
};

static void finish(id<MTLCommandBuffer> cmd,bool ok=true)
{
    [cmd commit];
    [cmd waitUntilCompleted];
    if (ok && cmd.error) NSLog(@"%@",cmd.error);
    CHECK(cmd.status==(ok?MTLCommandBufferStatusCompleted:MTLCommandBufferStatusError));
}

template<typename T>
static T load(HostChannel &host,uint64_t a)
{
    T v;
    std::memcpy(&v,host.translate(a,sizeof(T),3),sizeof(T));
    return v;
}
static Header inspect(HostChannel &host,id<MTLAccelerationStructure> as)
{
    auto base=[(id)as backing]->gpuAddress();
    auto h=load<Header>(host,base);
    CHECK(h.self==base && h.root==base+rootOffset(h.instances,h.nodes));
    CHECK(h.size<=as.size && h.compacted==total(h.instances,h.nodes)+h.payload);
    CHECK(load<uint32_t>(host,h.root-4)==UINT32_MAX);
    return h;
}
static Box checkTree(HostChannel &host,Header h,uint32_t i)
{
    auto a=h.root+i*64;
    auto leaf=load<Leaf>(host,a);
    Box box;
    if (leaf.type&Terminal) {
        box.add(leaf.p[0]); box.add(leaf.p[1]);
        if (!(leaf.type&(Bounds|Top))) {
            CHECK(!leaf.geometry && leaf.table==3 && !leaf.id && leaf.type==Terminal);
            box.add(leaf.p[2]);
        }
        return box;
    }
    auto n=load<Inner>(host,a);
    CHECK(n.count>=2 && n.count<=8 && n.first>i && n.first+n.count<=h.nodes);
    for (unsigned k=0;k<n.count;++k) {
        CHECK(load<uint32_t>(host,h.root-4*(n.first+k+1))==i);
        auto child=checkTree(host,h,n.first+k);
        for (unsigned j=0;j<3;++j) {
            uint32_t bits=uint32_t(n.base[j])<<16;
            float base;
            std::memcpy(&base,&bits,4);
            const auto unit=std::ldexp(1.0,n.exponent[j]-134);
            CHECK(base+n.extent[k][0][j]*unit<=child.lo.v[j]);
            CHECK(base+n.extent[k][1][j]*unit>=child.hi.v[j]);
        }
        box.add(child.lo); box.add(child.hi);
    }
    return box;
}
static void quantizedBounds()
{
    for (int e=-133;e<120;++e) {
        const float span=std::ldexp(255.f,e);
        xmetal::bvh::Point end{{std::nextafter(span,0.f),span,std::nextafter(span,INFINITY)}};
        Builder b;
        b.primitives.resize(2);
        b.primitives[0].box.add({});
        b.primitives[1].box.add(end);
        Header h;
        h.size=total(0,3);
        std::vector<uint8_t> bytes;
        CHECK(b.encode(h,bytes));
        Inner n;
        std::memcpy(&n,bytes.data()+h.root,sizeof(n));
        for (unsigned j=0;j<3;++j) {
            const int exp=n.exponent[j]-134;
            CHECK(exp==e+(j!=0));
            CHECK(std::ldexp(double(n.extent[1][0][j]),exp)<=end.v[j]);
            CHECK(std::ldexp(double(n.extent[1][1][j]),exp)>=end.v[j]);
        }
    }
}
static void metal4(id<MTLDevice> d,HostChannel &host,id<MTLBuffer> scratch)
{
    auto allocator=[d newCommandAllocatorWithDescriptor:[MTL4CommandAllocatorDescriptor new] error:nil];
    auto queue=[d newMTL4CommandQueueWithDescriptor:[MTL4CommandQueueDescriptor new] error:nil];
    auto cmd=[d newCommandBuffer];
    auto set=[d newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil];
    CHECK(allocator && queue && cmd && set);
    auto begin=[&] {
        [cmd beginCommandBufferWithAllocator:allocator];
        [cmd useResidencySet:set];
        return [cmd computeCommandEncoder];
    };
    auto finish=[&](id<MTL4ComputeCommandEncoder> e,bool ok) {
        CHECK(e.stages&MTLStageAccelerationStructure);
        [e endEncoding];
        [cmd endCommandBuffer];
        auto ready=dispatch_semaphore_create(0);
        auto options=[MTL4CommitOptions new];
        __block NSError *error=nil;
        [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
            error=feedback.error;
            dispatch_semaphore_signal(ready);
        }];
        __unsafe_unretained id<MTL4CommandBuffer> commands[]={cmd};
        [queue commit:commands count:1 options:options];
        CHECK(!dispatch_semaphore_wait(ready,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)));
        if (ok && error) NSLog(@"%@",error);
        CHECK(ok==!error);
    };
    _Float16 vertices[][2]={{0,0},{1,0},{0,1}};
    auto v=[d newBufferWithBytes:vertices length:sizeof(vertices) options:0];
    auto result=[d newBufferWithLength:8 options:0];
    auto t=[MTL4AccelerationStructureTriangleGeometryDescriptor new];
    t.vertexBuffer=MTL4BufferRange(v.gpuAddress);
    t.vertexFormat=MTLAttributeFormatHalf2;
    t.triangleCount=1;
    auto desc=[MTL4PrimitiveAccelerationStructureDescriptor new];
    desc.usage=MTLAccelerationStructureUsageRefit;
    desc.geometryDescriptors=@[t];
    auto as=[d newAccelerationStructureWithDescriptor:desc];
    auto copy=[d newAccelerationStructureWithDescriptor:desc];
    CHECK(as && copy);
    for (id item in @[v,result,scratch,as,copy]) [set addAllocation:item];
    [set commit];
    const auto work=MTL4BufferRange(scratch.gpuAddress,scratch.length);
    auto e=begin();
    [e buildAccelerationStructure:as descriptor:desc scratchBuffer:work];
    [e copyAccelerationStructure:as toAccelerationStructure:copy];
    [e writeCompactedAccelerationStructureSize:copy toBuffer:MTL4BufferRange(result.gpuAddress,8)];
    t.triangleCount=2;
    finish(e,true);
    t.triangleCount=1;
    CHECK(inspect(host,copy).compacted==*(uint64_t *)result.contents);
    MTLIndirectAccelerationStructureInstanceDescriptor inst{};
    float matrix[]={1,0,0,0,1,0,0,0,1,-1,0,0};
    std::memcpy(&inst.transformationMatrix,matrix,sizeof(matrix));
    inst.userID=0xabcd; inst.mask=3;
    inst.accelerationStructureID=copy.gpuResourceID;
    auto data=[d newBufferWithBytes:&inst length:sizeof(inst) options:0];
    auto count=[d newBufferWithLength:4 options:0];
    auto top=[MTL4IndirectInstanceAccelerationStructureDescriptor new];
    top.maxInstanceCount=2;
    top.instanceDescriptorBuffer=MTL4BufferRange(data.gpuAddress);
    top.instanceCountBuffer=MTL4BufferRange(count.gpuAddress);
    auto world=[d newAccelerationStructureWithDescriptor:top];
    CHECK(world);
    for (id item in @[data,count,world]) [set addAllocation:item];
    [set commit];
    e=begin();
    [e refitAccelerationStructure:as descriptor:desc destination:copy scratchBuffer:work
                          options:MTLAccelerationStructureRefitOptionVertexData];
    [e buildAccelerationStructure:world descriptor:top scratchBuffer:work];
    *(_Float16 *)v.contents=-4;
    *(uint32_t *)count.contents=1;
    finish(e,true);
    auto h=inspect(host,world);
    CHECK(h.instances==1 && h.box.lo.v[0]==-5 && inspect(host,as).box.lo.v[0]==0);
    CHECK(load<Instance>(host,h.self+sizeof(h)).user==0xabcd);
    t.vertexBuffer=MTL4BufferRange(v.gpuAddress,sizeof(vertices)-2);
    e=begin();
    [e buildAccelerationStructure:as descriptor:desc scratchBuffer:work];
    finish(e,false);
    [set removeAllocation:copy];
    [set commit];
    e=begin();
    [e buildAccelerationStructure:world descriptor:top scratchBuffer:work];
    finish(e,false);
}
static void hits(id<MTLDevice> d,id<MTLAccelerationStructure> packed,HostChannel *host)
{
    const float x[]={-7,-15,3.25f,2};
    uint32_t result[4]{};
    if (host) {
        auto h=inspect(*host,packed);
        auto n=load<Inner>(*host,h.root);
        CHECK(n.count==2);
        for (unsigned i=0;i<4;++i) for (unsigned k=0;k<2;++k) {
            auto leaf=load<Leaf>(*host,h.root+64*(n.first+k));
            auto &a=leaf.p[0].v,&b=leaf.p[1].v,&c=leaf.p[2].v;
            auto u=b[0]-a[0],v=c[0]-a[0],s=b[1]-a[1],t=c[1]-a[1],det=u*t-v*s;
            CHECK(det!=0);
            auto w0=((x[i]-a[0])*t-v*(.25f-a[1]))/det,w1=(u*(.25f-a[1])-(x[i]-a[0])*s)/det;
            if (w0>=0 && w1>=0 && w0+w1<=1) result[i]=leaf.id+1;
        }
    } else {
        NSString *shader=@R"(
            #include <metal_stdlib>
            #include <metal_raytracing>
            using namespace metal;
            using namespace metal::raytracing;
            kernel void hit(primitive_acceleration_structure scene [[buffer(0)]],
                            constant float *x [[buffer(1)]], device uint *out [[buffer(2)]],
                            uint i [[thread_position_in_grid]]) {
                ray r;
                r.origin=float3(x[i],.25f,2.f);
                r.direction=float3(0.f,0.f,-1.f);
                r.min_distance=0.f;
                r.max_distance=10.f;
                intersector<triangle_data> query;
                query.assume_geometry_type(geometry_type::triangle);
                query.force_opacity(forced_opacity::opaque);
                auto hit=query.intersect(r,scene);
                out[i]=hit.type==intersection_type::triangle?hit.primitive_id+1:0;
            }
        )";
        NSError *error=nil;
        auto lib=[d newLibraryWithSource:shader options:nil error:&error];
        if (!lib) NSLog(@"%@",error);
        CHECK(lib);
        auto pipeline=[d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"hit"] error:&error];
        auto buffer=[d newBufferWithLength:sizeof(result) options:0];
        CHECK(pipeline && buffer);
        auto cmd=[[d newCommandQueue] commandBuffer];
        auto e=[cmd computeCommandEncoder];
        [e setComputePipelineState:pipeline];
        [e setAccelerationStructure:packed atBufferIndex:0];
        [e setBytes:x length:sizeof(x) atIndex:1];
        [e setBuffer:buffer offset:0 atIndex:2];
        [e dispatchThreads:MTLSizeMake(4,1,1) threadsPerThreadgroup:MTLSizeMake(4,1,1)];
        [e endEncoding];
        finish(cmd);
        std::memcpy(result,buffer.contents,sizeof(result));
    }
    std::printf("%s reference hits = %u %u %u %u\n",host?"Decoded A8xx":"Apple Metal",result[0],result[1],result[2],result[3]);
    CHECK(result[0]==1 && result[1]==0 && result[2]==2 && result[3]==0);
}
static void dispatch(id<MTLDevice> d,id<MTLAccelerationStructure> as,RayChannel *trace,const char *path)
{
    auto data=[NSData dataWithContentsOfFile:[NSString stringWithUTF8String:path]];
    CHECK(data.length);
    NSError *error=nil;
    auto bytes=dispatch_data_create(data.bytes,data.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    auto lib=[d newLibraryWithData:bytes error:&error];
    if (!lib) NSLog(@"%@",error);
    CHECK(lib);
    auto shifted=[lib newFunctionWithName:@"shifted"];
    CHECK(shifted && ![d newComputePipelineStateWithFunction:shifted error:&error] && error);
    error=nil;
    auto queue=[d newCommandQueue];
    MTLAccelerationStructureInstanceDescriptor records[2]{};
    for (unsigned i=0;i<2;++i) {
        float mat[]={1,0,0,0,1,0,0,0,1,float(i),0,0};
        std::memcpy(&records[i].transformationMatrix,mat,sizeof(mat));
        records[i].mask=15;
    }
    auto top=[MTLInstanceAccelerationStructureDescriptor descriptor];
    top.instanceDescriptorBuffer=[d newBufferWithBytes:records length:sizeof(records) options:0];
    top.instanceCount=2;
    top.instancedAccelerationStructures=@[as];
    auto world=[d newAccelerationStructureWithDescriptor:top];
    auto scratch=[d newBufferWithLength:[d accelerationStructureSizesWithDescriptor:top].buildScratchBufferSize options:0];
    CHECK(world && scratch);
    auto build=[queue commandBuffer];
    auto encoder=[build accelerationStructureCommandEncoder];
    [encoder buildAccelerationStructure:world descriptor:top scratchBuffer:scratch scratchBufferOffset:0];
    [encoder endEncoding];
    finish(build);
    for (unsigned i=0;i<3;++i) {
        auto scene=i==2?world:as;
        auto fn=[lib newFunctionWithName:i==2?@"instanced":i?@"detailed":@"closest"];
        CHECK(fn);
        auto pso=[d newComputePipelineStateWithFunction:fn error:&error];
        if (!pso) NSLog(@"%@",error);
        CHECK(pso);
        const uint32_t source=i==1?32:4,target=i==1?16:4;
        auto src=[d newBufferWithLength:64*source+16 options:0];
        auto dst=[d newBufferWithLength:64*target+16 options:0];
        trace->base[0]=[(id)scene backing]->gpuAddress(); trace->words[0]=uint32_t(scene.size/4);
        trace->base[1]=src.gpuAddress+16; trace->words[1]=64*source/4;
        trace->base[2]=dst.gpuAddress+16; trace->words[2]=64*target/4;
        for (unsigned k=0;k<6;++k) {
            auto cmd=[queue commandBuffer];
            auto e=[cmd computeCommandEncoder];
            [e setComputePipelineState:pso];
            if (i==2) [e useResource:as usage:MTLResourceUsageRead];
            [e setAccelerationStructure:k==3?(i==2?as:world):scene atBufferIndex:3*i];
            if (k==1) [e setAccelerationStructure:nil atBufferIndex:3*i];
            [e setBuffer:src offset:k==2?32:16 atIndex:3*i+1];
            [e setBuffer:k==5?src:dst offset:k==4?32:16 atIndex:3*i+2];
            [e dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
            [e endEncoding];
            finish(cmd,k==0);
            CHECK(trace->dispatches==i+1);
        }
    }
    std::puts("PM4 capture passed: 3 BLAS/TLAS kernels, 3 UAVs, shifted, nil, wrong AS, short input/output and alias rejected");
}
static void payload(id<MTLDevice> d,HostChannel *host,RayChannel *trace=nullptr,const char *path=nullptr)
{
    float vertices[][3]={{0,0,0},{1,0,0},{0,1,0},{3,0,0},{4,0,0},{3,1,0}};
    uint32_t data[]={100,1,200,2};
    auto t=[MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
    t.vertexBuffer=[d newBufferWithBytes:vertices length:sizeof(vertices) options:0];
    t.vertexStride=12;
    t.triangleCount=2;
    t.primitiveDataBuffer=[d newBufferWithBytes:data length:sizeof(data) options:0];
    t.primitiveDataElementSize=4;
    t.primitiveDataStride=8;
    auto desc=[MTLPrimitiveAccelerationStructureDescriptor descriptor];
    desc.geometryDescriptors=@[t];
    desc.usage=MTLAccelerationStructureUsageRefit;
    auto plan=[d accelerationStructureSizesWithDescriptor:desc];
    auto as=[d newAccelerationStructureWithDescriptor:desc];
    auto q=[d newCommandQueue];
    auto scratch=[d newBufferWithLength:std::max(plan.buildScratchBufferSize,plan.refitScratchBufferSize)
                                options:MTLResourceStorageModePrivate];
    auto out=[d newBufferWithLength:8 options:0];
    CHECK(as && scratch && out);
    auto cmd=[q commandBuffer];
    auto enc=[cmd accelerationStructureCommandEncoder];
    [enc buildAccelerationStructure:as descriptor:desc scratchBuffer:scratch scratchBufferOffset:0];
    [enc writeCompactedAccelerationStructureSize:as toBuffer:out offset:0 sizeDataType:MTLDataTypeULong];
    [enc endEncoding];
    finish(cmd);
    const auto bytes=*(uint64_t *)out.contents;
    CHECK(bytes && bytes<=as.size);
    auto packed=[d newAccelerationStructureWithSize:bytes];
    cmd=[q commandBuffer];
    enc=[cmd accelerationStructureCommandEncoder];
    [enc copyAndCompactAccelerationStructure:as toAccelerationStructure:packed];
    [enc endEncoding];
    finish(cmd);
    ((uint32_t *)t.primitiveDataBuffer.contents)[0]=300;
    ((float *)t.vertexBuffer.contents)[0]=-12;
    for (auto opt:{MTLAccelerationStructureRefitOptionVertexData,MTLAccelerationStructureRefitOptionPerPrimitiveData}) {
        cmd=[q commandBuffer];
        enc=[cmd accelerationStructureCommandEncoder];
        [enc refitAccelerationStructure:packed descriptor:desc destination:nil scratchBuffer:scratch
                    scratchBufferOffset:0 options:opt];
        [enc endEncoding];
        finish(cmd);
        if (host) {
            auto h=inspect(*host,packed);
            CHECK(h.payload==8 && h.box.lo.v[0]==-12 && h.size==bytes);
            auto a=h.self+h.compacted-h.payload;
            CHECK(load<uint32_t>(*host,a)==(opt==MTLAccelerationStructureRefitOptionVertexData?100:300));
            CHECK(load<uint32_t>(*host,a+4)==200);
            CHECK(load<Leaf>(*host,h.root+128).primitiveOffset==4);
        }
        ((float *)t.vertexBuffer.contents)[0]=-24;
    }
    hits(d,packed,host);
    if (trace && path) dispatch(d,packed,trace,path);
    std::printf("%s AS build %lu bytes, compact %llu bytes, vertex and primitive refit passed\n",
                d.name.UTF8String,as.size,bytes);
}
int main(int argc,char **argv)
{
    Events events;
    @autoreleasepool {
        if (argc==2 && !std::strcmp(argv[1],"--apple")) {
            auto mac=MTLCreateSystemDefaultDevice();
            CHECK(mac.supportsRaytracing);
            payload(mac,nullptr);
            return 0;
        }
        auto channel=std::make_unique<RayChannel>(events);
        auto *trace=channel.get();
        auto &host=trace->host;
        host.params.flags|=NativeAdrenoParamsImportRwCoherent;
        host.allowPrivateBuffers=true;
        host.allowBatch=true;
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        id<MTLDevice> d=(id)[[xMetalDevice alloc] initWithSession:std::move(session)];
        auto q=[d newCommandQueue];
        float vertices[][3]={{0,0,0},{1,0,0},{0,1,0}};
        uint16_t indices[]={0,1,2,0};
        auto t=[MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
        t.vertexBuffer=[d newBufferWithBytes:vertices length:sizeof(vertices) options:0];
        t.vertexFormat=MTLAttributeFormatFloat3;
        t.vertexStride=12;
        t.indexBuffer=[d newBufferWithBytes:indices length:sizeof(indices) options:0];
        t.indexType=MTLIndexTypeUInt16;
        t.triangleCount=1; t.opaque=YES;
        t.intersectionFunctionTableOffset=3;
        Box boxes[9];
        for (int i=0;i<9;++i) boxes[i]={{{float(i),-0.1f,-1}},{{float(i)+0.5f,1,3}}};
        boxes[8].hi.v[0]=4078;
        auto a=[MTLAccelerationStructureBoundingBoxGeometryDescriptor descriptor];
        a.boundingBoxBuffer=[d newBufferWithBytes:boxes length:sizeof(boxes) options:0];
        a.boundingBoxStride=sizeof(Box); a.boundingBoxCount=9;
        auto desc=[MTLPrimitiveAccelerationStructureDescriptor descriptor];
        desc.geometryDescriptors=@[t,a];
        desc.usage=MTLAccelerationStructureUsageRefit;
        auto sizes=[d accelerationStructureSizesWithDescriptor:desc];
        CHECK(sizes.accelerationStructureSize && sizes.refitScratchBufferSize && sizes.buildScratchBufferSize);
        CHECK([d heapAccelerationStructureSizeAndAlignWithDescriptor:desc].size>=sizes.accelerationStructureSize);
        auto as=[d newAccelerationStructureWithDescriptor:desc];
        auto scratch=[d newBufferWithLength:sizes.buildScratchBufferSize options:MTLResourceStorageModePrivate];
        auto size=[d newBufferWithLength:16 options:0];
        auto cmd=[q commandBuffer];
        auto enc=[cmd accelerationStructureCommandEncoder];
        CHECK(as && scratch && size && enc);
        [enc buildAccelerationStructure:as descriptor:desc scratchBuffer:scratch scratchBufferOffset:0];
        [enc writeCompactedAccelerationStructureSize:as toBuffer:size offset:0];
        [enc writeCompactedAccelerationStructureSize:as toBuffer:size offset:8 sizeDataType:MTLDataTypeULong];
        [enc endEncoding];
        t.triangleCount=2;
        ((float *)t.vertexBuffer.contents)[0]=-2;
        finish(cmd);
        t.triangleCount=1;
        auto h=inspect(host,as);
        CHECK(h.leaves==10 && h.geometryCount==2 && h.compacted<h.size && !h.instances);
        CHECK(((uint32_t *)size.contents)[0]==h.compacted && ((uint64_t *)size.contents)[1]==h.compacted);
        auto box=checkTree(host,h,0);
        CHECK(box.lo.v[0]==-2 && box.hi.v[0]==4078 && !std::memcmp(&h.box,&box,sizeof(box)));
        quantizedBounds();
        auto clone=[d newAccelerationStructureWithDescriptor:desc];
        auto small=[d newAccelerationStructureWithSize:h.compacted];
        cmd=[q commandBuffer];
        enc=[cmd accelerationStructureCommandEncoderWithDescriptor:[MTLAccelerationStructurePassDescriptor new]];
        [enc copyAccelerationStructure:as toAccelerationStructure:clone];
        [enc copyAndCompactAccelerationStructure:clone toAccelerationStructure:small];
        [enc endEncoding];
        finish(cmd);
        auto copy=inspect(host,clone),compact=inspect(host,small);
        CHECK(copy.root!=h.root && copy.size==h.size && compact.root!=copy.root && compact.size==h.compacted);
        CHECK(!std::memcmp(host.translate(compact.root,64*h.nodes,3),host.translate(h.root,64*h.nodes,3),64*h.nodes));
        MTLAccelerationStructureUserIDInstanceDescriptor inst{};
        float matrix[12]={1,0,0,0,1,0,0,0,1,5,6,7};
        std::memcpy(&inst.transformationMatrix,matrix,sizeof(matrix));
        inst.mask=255; inst.userID=0x1234;
        auto top=[MTLInstanceAccelerationStructureDescriptor descriptor];
        top.instanceCount=1;
        top.instanceDescriptorStride=sizeof(inst);
        top.instanceDescriptorType=MTLAccelerationStructureInstanceDescriptorTypeUserID;
        top.instanceDescriptorBuffer=[d newBufferWithBytes:&inst length:sizeof(inst) options:0];
        top.instancedAccelerationStructures=@[small];
        auto world=[d newAccelerationStructureWithDescriptor:top];
        CHECK(world);
        ((float *)t.vertexBuffer.contents)[0]=-8;
        cmd=[q commandBuffer];
        enc=[cmd accelerationStructureCommandEncoder];
        [enc refitAccelerationStructure:small descriptor:desc destination:nil scratchBuffer:scratch scratchBufferOffset:0];
        [enc buildAccelerationStructure:world descriptor:top scratchBuffer:scratch scratchBufferOffset:0];
        [enc endEncoding];
        finish(cmd);
        CHECK(checkTree(host,inspect(host,small),0).lo.v[0]==-8);
        CHECK(checkTree(host,h,0).lo.v[0]==-2);
        auto w=inspect(host,world);
        CHECK(w.instances==1 && w.box.lo.v[0]==-3 && w.box.hi.v[2]==10);
        auto r=load<Instance>(host,w.self+sizeof(Header));
        CHECK(r.root==compact.root && r.user==0x1234 && r.inverse.m[1][3]==-6 && r.transform.m[2][3]==7);
        ((uint16_t *)t.indexBuffer.contents)[0]=12;
        cmd=[q commandBuffer];
        enc=[cmd accelerationStructureCommandEncoder];
        [enc buildAccelerationStructure:as descriptor:desc scratchBuffer:scratch scratchBufferOffset:0];
        [enc endEncoding];
        finish(cmd,false);
        CHECK(checkTree(host,h,0).lo.v[0]==-2);
        t.vertexStride=8;
        CHECK(![d accelerationStructureSizesWithDescriptor:desc].accelerationStructureSize);
        std::memset(top.instanceDescriptorBuffer.contents,0,sizeof(inst));
        cmd=[q commandBuffer];
        enc=[cmd accelerationStructureCommandEncoder];
        [enc buildAccelerationStructure:world descriptor:top scratchBuffer:scratch scratchBufferOffset:0];
        [enc endEncoding];
        finish(cmd,false);
        CHECK(inspect(host,world).box.lo.v[0]==-3);
        metal4(d,host,scratch);
        payload(d,&host,trace,argc==2?argv[1]:nullptr);
    }
    CHECK(events.allocations==events.frees && events.submissions && events.waits==events.submissions);
    std::printf("AS build, copy, compact, refit, instances, bounds, invalid input passed (%u submissions)\n",events.submissions);
}
