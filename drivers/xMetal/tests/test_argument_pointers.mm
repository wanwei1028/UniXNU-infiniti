// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetal4.h"
#import "../xMetalLibrary.h"
#include "HostChannel.hpp"
#include "../NativePrograms.hpp"
#include "A840GeneralCompute.hpp"
using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (PointerTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalComputePipelineState (SpecializedInputs)
- (LiveProgram)generalVariantForLocalSize:(std::array<uint32_t,3>)localSize
                           storageFormats:(const std::array<xmetal::air::TextureFormat,128> &)formats
                         threadgroupBytes:(const std::array<uint32_t,31> &)tg
                           nonUniformGrid:(BOOL)partial status:(IOReturn *)error;
@end

// These AIR templates have conditional Float3 fields at slots 16 and above.
// A descriptor made from the specialized signature must survive PSO creation
// and materialize a device program without requiring the discarded fields.
static void specializedInputs(xMetalDevice *device, xMetalLibrary *lib)
{
    for (NSString *name in @[@"blend_inc_add_8x_generic", @"blend_inc_init_8x_generic",
                            @"copy_generic", @"copy_indexed_u8_generic", @"copy_indexed_u16_generic",
                            @"copy_indexed_u32_generic", @"blend_generic", @"blend_indexed_u8_generic",
                            @"blend_indexed_u16_generic", @"blend_indexed_u32_generic",
                            @"skin_LBS", @"skin_var", @"skin_copy_as_fallback"]) @autoreleasepool {
        auto base=[lib newFunctionWithName:name];
        auto values=[xMetalFunctionConstantValues new];
        const uint32_t zero=0;
        for (MTLFunctionConstant *k in base.functionConstantsDictionary.allValues) if (k.required) {
            CHECK(k.type==MTLDataTypeBool || k.type==MTLDataTypeInt || k.type==MTLDataTypeUInt);
            [values setConstantValue:&zero type:k.type atIndex:k.index];
        }
        NSError *error=nil;
        auto fn=[lib newFunctionWithName:name constantValues:values error:&error];
        CHECK(fn && !error && fn.stageInputAttributes.count &&
              fn.stageInputAttributes.count<base.stageInputAttributes.count);
        auto stage=[MTLStageInputOutputDescriptor stageInputOutputDescriptor];
        unsigned stride=0;
        for (MTLAttribute *a in fn.stageInputAttributes) if (a.active) {
            CHECK(a.attributeType==MTLDataTypeFloat3 && a.attributeIndex<16);
            auto field=stage.attributes[a.attributeIndex];
            field.bufferIndex=30;
            field.offset=stride;
            field.format=MTLAttributeFormatFloat3;
            stride+=12;
        }
        CHECK(stride==12 || stride==96);
        stage.layouts[30].stride=stride;
        stage.layouts[30].stepFunction=MTLStepFunctionThreadPositionInGridX;
        stage.layouts[30].stepRate=1;
        auto desc=[MTLComputePipelineDescriptor new];
        desc.computeFunction=(id<MTLFunction>)fn;
        desc.stageInputDescriptor=stage;
        auto state=[device newComputePipelineStateWithDescriptor:desc options:0 reflection:nil error:&error];
        CHECK(state && !error);
        std::array<xmetal::air::TextureFormat,128> formats{};
        std::array<uint32_t,31> memory{};
        IOReturn status=0;
        auto variant=[state generalVariantForLocalSize:(std::array<uint32_t,3>{8,8,1})
                                      storageFormats:formats threadgroupBytes:memory
                                      nonUniformGrid:NO status:&status];
        CHECK(!status && variant && variant->primary &&
              sm8850gpu::compute::supportsGeneralCompute(*variant->primary));
        stage.attributes[16].format=MTLAttributeFormatFloat3;
        stage.attributes[16].bufferIndex=30;
        desc.stageInputDescriptor=stage;
        CHECK(![device newComputePipelineStateWithDescriptor:desc error:&error] && error);
    }
    std::puts("PASS SceneKit 13 specialized stage input pipelines and 13 stale descriptor rejections");
}
struct Capture final : Channel {
    HostChannel host;
    uint64_t table=0, src=0, dst=0, indices=0;
    explicit Capture(Events &e):host(e) {}
    IOReturn map(uint32_t t,void **p,uint64_t *n) override { return host.map(t,p,n); }
    IOReturn unmap(uint32_t t,void *p) override { return host.unmap(t,p); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t method,const void *in,size_t n,void *out,size_t len) override {
        if (method!=NativeAdrenoMethodWaitFence) return host.call(method,in,n,out,len);
        CHECK(host.busy && host.batch.buffer_count==1);
        auto &ib=host.ib;
        auto *first=static_cast<const uint32_t *>(host.bo(ib.handle).data), *last=first+ib.bytes/4;
        const auto *body=(size_t(last-first)>=sm8850gpu::context::prefixWords &&
            !std::memcmp(first,sm8850gpu::context::prefix.data(),sm8850gpu::context::commonWords*4))
            ? first+sm8850gpu::context::prefixWords : first;
        const auto *base=std::find(body,last,sm8850gpu::compute::detail::pkt4(0xa9f8,2));
        const auto *size=std::find(body,last,sm8850gpu::compute::detail::pkt4(0xaa00,1));
        CHECK(last-base>2 && last-size>1 && size[1]==(indices ? 4u : 3u));
        auto *d=reinterpret_cast<const uint32_t *>(host.translate(base[1]|(uint64_t(base[2])<<32),64*size[1],1));
        auto va=[&](unsigned i){return d[i*16]|(uint64_t(d[i*16+1]&0x1ffffu)<<32);};
        CHECK(va(0)==table && va(1)==src && va(size[1]-1)==dst);
        if (indices) CHECK(va(2)==indices);
        ++host.events.waits;
        host.busy=false;
        return kIOReturnSuccess;
    }
};
int main(int argc, char **argv) {
    CHECK(argc==2 || argc==3);
    Events events;
    @autoreleasepool {
        auto channel=std::make_unique<Capture>(events);
        auto *cap=channel.get();
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto device=[[xMetalDevice alloc] initWithSession:session];
        NSError *err=nil;
        auto data=[NSData dataWithContentsOfFile:[NSString stringWithUTF8String:argv[1]]];
        CHECK(data.length);
        auto region=dispatch_data_create(data.bytes,data.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        auto lib=[device newLibraryWithData:region error:&err];
        auto queue=[device newCommandQueue];
        CHECK(lib && queue && !err);
        specializedInputs(device,lib);
        auto make=[&]{return [device newBufferWithLength:512 options:0];};
        auto dst=make(),src=make(),indices=make(),table=make();
        cap->src=src.gpuAddress; cap->table=table.gpuAddress+16; cap->dst=dst.gpuAddress+32;
        for (bool indexed : {false,true}) @autoreleasepool {
            auto fn=[lib newFunctionWithName:indexed ? @"scn_osd_synchronize_indexed_coarse_positions" :
                                                         @"scn_osd_synchronize_coarse_positions"];
            auto state=[device newComputePipelineStateWithFunction:fn error:&err];
            CHECK(fn && state && !err);
            cap->indices=indexed ? 0 : indices.gpuAddress+8;
            auto *fields=static_cast<uint64_t *>(table.contents)+2;
            fields[1]=cap->indices; fields[2]=(16ull<<32)|3;
            auto writable=[(id<MTLDevice>)device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&err];
            CHECK(writable && !err);
            [writable addAllocation:(id)dst];
            for (int mode=0;mode<10;++mode) @autoreleasepool {
                fields[0]=mode==1 ? 0 : mode==2 ? dst.gpuAddress+513 : cap->dst;
                auto command=mode==4 ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
                auto encoder=[command computeCommandEncoder];
                [encoder setComputePipelineState:state];
                [encoder setBuffer:table offset:16 atIndex:0];
                [encoder setBuffer:src offset:0 atIndex:1];
                if (!indexed) [encoder useResource:(id)indices usage:MTLResourceUsageRead];
                if (mode<5 && mode!=3) [encoder useResource:(id)dst usage:MTLResourceUsageWrite];
                if (mode==9) [encoder useResource:(id)dst usage:MTLResourceUsageRead];
                [encoder dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(16,1,1)];
                [encoder endEncoding];
                if (mode==6) [writable commit];
                if (mode==5 || mode==6) [(id<MTLCommandBuffer>)command useResidencySet:writable];
                if (mode==7) [(id<MTLCommandQueue>)queue addResidencySet:writable];
                [command commit];
                if (mode==7) [(id<MTLCommandQueue>)queue removeResidencySet:writable];
                [command waitUntilCompleted];
                const bool ok=mode==0 || mode==4 || mode==6 || mode==7;
                CHECK((command.status==MTLCommandBufferStatusCompleted)==ok && bool(command.submittedFence)==ok);
            }
            auto desc=[MTL4ArgumentTableDescriptor new]; desc.maxBufferBindCount=2;
            auto bindings=[device newArgumentTableWithDescriptor:desc error:&err];
            auto set=[(id<MTLDevice>)device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&err];
            for (auto buf:{src,table,dst,indices}) [set addAllocation:(id)buf];
            [set commit];
            auto q=[device newMTL4CommandQueue];
            auto cmd=[device newCommandBuffer];
            auto allocator=[device newCommandAllocator];
            CHECK(q && cmd && allocator && bindings && set && !err);
            [cmd beginCommandBufferWithAllocator:allocator]; [cmd useResidencySet:set];
            auto enc=[cmd computeCommandEncoder];
            [enc setComputePipelineState:(id)state]; [enc setArgumentTable:bindings];
            [bindings setAddress:cap->table atIndex:0]; [bindings setAddress:cap->src atIndex:1];
            [enc dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(16,1,1)];
            [enc endEncoding]; [cmd endCommandBuffer];
            auto ready=dispatch_semaphore_create(0);
            auto options=[MTL4CommitOptions new];
            [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
                CHECK(!feedback.error); dispatch_semaphore_signal(ready);
            }];
            __unsafe_unretained id<MTL4CommandBuffer> cmds[]={cmd};
            [q commit:cmds count:1 options:options];
            CHECK(!dispatch_semaphore_wait(ready,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)));
        }
        CHECK(events.submissions==10 && events.waits==10);
        if (argc==3) {
            auto bytes=[NSData dataWithContentsOfFile:[NSString stringWithUTF8String:argv[2]]];
            auto callers=[device newLibraryWithData:dispatch_data_create(bytes.bytes,bytes.length,nullptr,
                                         DISPATCH_DATA_DESTRUCTOR_DEFAULT) error:&err];
            CHECK(callers && !err);
            cap->table=table.gpuAddress; cap->src=src.gpuAddress; cap->dst=dst.gpuAddress; cap->indices=0;
            for (bool inside : {false,true}) {
                auto call=[callers newFunctionWithName:inside ? @"insideKernel" : @"distanceKernel"];
                auto def=[lib newFunctionWithName:inside ? @"scn_is_inside_bezier_curve" : @"scn_distance_to_bezier_curve"];
                CHECK(call && def);
                auto pd=[MTLComputePipelineDescriptor new];
                pd.computeFunction=(id<MTLFunction>)call;
                auto links=[MTLLinkedFunctions new];
                links.functions=@[(id<MTLFunction>)def];
                pd.linkedFunctions=links;
                auto state=[device newComputePipelineStateWithDescriptor:pd error:&err];
                if (err) NSLog(@"%@",err);
                CHECK(state && !err);
                for (unsigned n=0;n<2;++n) {
                    auto cmd=[queue commandBuffer];
                    auto e=[cmd computeCommandEncoder];
                    [e setComputePipelineState:state];
                    [e setBuffer:table offset:0 atIndex:0];
                    [e setBuffer:src offset:0 atIndex:1];
                    [e setBuffer:dst offset:0 atIndex:2];
                    [e dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(16,1,1)];
                    [e endEncoding];
                    [cmd commit];
                    [cmd waitUntilCompleted];
                    if (cmd.error) NSLog(@"%@",cmd.error);
                    CHECK(cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence);
                }
                links.functions=@[(id<MTLFunction>)def,(id<MTLFunction>)def];
                pd.linkedFunctions=links;
                CHECK(![device newComputePipelineStateWithDescriptor:pd error:&err] && err);
                err=nil;
                links.functions=@[(id<MTLFunction>)call];
                pd.linkedFunctions=links;
                CHECK(![device newComputePipelineStateWithDescriptor:pd error:&err] && err);
                err=nil;
            }
            CHECK(events.submissions==14 && events.waits==14);
            std::puts("PASS SceneKit two linked atomic compute consumers, four PM4 captures and four rejected link lists");
        }
    }
    CHECK(events.waitForClose());
    std::puts("PASS SceneKit 2 argument-pointer kernels, 10 descriptor captures including Metal 4, 12 bad bindings rejected");
}
