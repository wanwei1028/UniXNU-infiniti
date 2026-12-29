// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <Metal/Metal.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <initializer_list>

#ifdef XMETAL_MESH_READBACK
#import "../xMetalRender.h"
#import "../xMetalLibrary.h"
#endif
#if defined(XMETAL_APPLE_REFERENCE) || defined(XMETAL_MESH_READBACK)
#define XMETAL_MESH_PIXELS 1
#define CHECK(x) do { if (!(x)) { std::fprintf(stderr,"%d: %s\n",__LINE__,#x); std::exit(1); } } while (0)

static void pixels(id<MTLDevice> d,MTLMeshRenderPipelineDescriptor *p,bool green,bool pair=false)
{
    NSError *error=nil;
    auto state=[d newRenderPipelineStateWithMeshDescriptor:p options:MTLPipelineOptionNone reflection:nil error:&error];
    if (error) NSLog(@"%@",error);
    CHECK(state && !error);
    constexpr NSUInteger side=64;
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:side height:side mipmapped:NO];
    td.usage=MTLTextureUsageRenderTarget;
    td.storageMode=MTLStorageModeShared;
    auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
    auto a=pass.colorAttachments[0];
    auto target=[d newTextureWithDescriptor:td];
    CHECK(target);
    a.loadAction=MTLLoadActionClear;
    a.storeAction=MTLStoreActionStore;
    auto cmd=[[d newCommandQueue] commandBuffer];
#ifdef XMETAL_MESH_READBACK
    id<MTLRenderCommandEncoder> enc=(id)[(xMetalCommandBuffer *)cmd renderCommandEncoderWithDescriptor:pass
                                                                                       colorTexture:(id)target];
#else
    a.texture=target;
    auto enc=[cmd renderCommandEncoderWithDescriptor:pass];
#endif
    CHECK(enc);
    [enc setRenderPipelineState:state];
    [enc drawMeshThreadgroups:MTLSizeMake(1,1,1) threadsPerObjectThreadgroup:MTLSizeMake(1,1,1)
                 threadsPerMeshThreadgroup:MTLSizeMake(pair?6:3,1,1)];
    [enc endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    if (cmd.error) NSLog(@"%@",cmd.error);
    CHECK(cmd.status==MTLCommandBufferStatusCompleted);
    uint32_t out[side*side]{};
    [target getBytes:out bytesPerRow:side*4 fromRegion:MTLRegionMake2D(0,0,side,side) mipmapLevel:0];
    for (unsigned i=0;i<side*side;++i)
        CHECK(out[i]==((green || (pair && i%side>=side/2)) ? 0xff00ff00u : 0xff0000ffu));
    std::printf("PASS mesh %s, 4096 pixels\n",pair ? "pair" : green ? "green" : "red");
    std::fflush(stdout);
}
#else
#import "../RecordedWork.hpp"
#include "HostChannel.hpp"
#include <CommonCrypto/CommonDigest.h>
#include <algorithm>
#include "xMetalAir2Nir.hpp"
#include "xMetalMesh.hpp"
#include "A840Compute.hpp"
#include "A840Draw.hpp"
#include "A840Context.hpp"
#include <xMetal/tests/A8xxRenderOracle.hpp>
#import "../xMetalRender.h"
#import "../xMetal4.h"
using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (MeshTesting)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

struct MeshCapture final : Channel {
    HostChannel host;
    uint64_t generated=0;
    unsigned copies=0,clears=0;
    bool expectClear=false;
    bool mesh=false,green=false;
    uint32_t groups=1,vertices=3;
    std::vector<uint8_t> code,kernel,quads;
    explicit MeshCapture(Events &e):host(e) {}
    IOReturn map(uint32_t t,void **p,uint64_t *n) override { return host.map(t,p,n); }
    IOReturn unmap(uint32_t t,void *p) override { return host.unmap(t,p); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t m,const void *input,size_t bytes,void *out,size_t n) override
    {
        if (m!=NativeAdrenoMethodWaitFence) return host.call(m,input,bytes,out,n);
        CHECK(host.busy && host.batch.buffer_count==1);
        const auto &ib=host.ib;
        auto root=static_cast<const uint32_t *>(host.bo(ib.handle).data);
        if (mesh && root[0]==0x70758005) {
            CHECK(!generated && ib.bytes==28 && root[1]==1);
            host.replay(ib);
            ++copies;
        } else if (expectClear) {
            CHECK(!generated);
            constexpr auto start=sm8850gpu::context::commonWords;
            a8xx_test::PassTrace pass{};
            CHECK(ib.bytes>4*start && pass.decode(root+start,ib.bytes/4-start));
            CHECK(pass.clears==1 && pass.stores==1 && !pass.loads && !pass.jumps);
            ++clears;
        } else if (!mesh) {
            auto &program=host.program(ib,0xa9b3);
            CHECK(program.permissions==1 && !kernel.empty() && program.bytes>=kernel.size() &&
                  !std::memcmp(program.data,kernel.data(),kernel.size()));
        } else if (!generated) {
            CHECK(ib.bytes==sm8850gpu::compute::ibWords*4);
            auto &program=host.program(ib,0xa9b3);
            const auto &binary=vertices==6 ? quads : code;
            CHECK(!binary.empty() && program.bytes>=binary.size() && !std::memcmp(program.data,binary.data(),binary.size()));
            auto p=static_cast<const uint32_t *>(host.bo(ib.handle-1).data);
            auto va=[](const uint32_t *v){ return v[0]|(uint64_t(v[1]&0x1ffff)<<32); };
            CHECK(p[2]==groups*256 && p[18]==groups*256 && va(p)!=va(p+16));
            const auto *payload=reinterpret_cast<const uint32_t *>(host.translate(va(p),16,3));
            CHECK(payload[green]==0x3f800000 && !payload[!green] && !payload[2] && payload[3]==0x3f800000);
            generated=va(p+16);
            CHECK(host.translate(generated,1024,3));
        } else {
            auto first=static_cast<const uint32_t *>(host.bo(ib.handle).data),last=first+ib.bytes/4;
            auto has=[&](std::initializer_list<uint32_t> words){
                return std::search(first,last,words.begin(),words.end())!=last;
            };
            auto nested=std::find(first,last,sm8850gpu::pkt7(0x3f,3));
            if (nested!=last) {
                CHECK(last-nested>=4 && nested[3]);
                first=reinterpret_cast<const uint32_t *>(host.translate(nested[1]|(uint64_t(nested[2])<<32),nested[3]*4,1));
                last=first+nested[3];
            }
            CHECK(has({0x184,1,vertices*groups}) &&
                  has({uint32_t(generated),uint32_t(generated>>32),vertices*groups*32}));
            generated=0;
        }
        ++host.events.waits;
        host.busy=false;
        return kIOReturnSuccess;
    }
};

static void draw(id<MTLDevice> device,MTLMeshRenderPipelineDescriptor *p,MeshCapture &trace,bool green)
{
    NSError *error=nil;
    p.supportIndirectCommandBuffers=YES;
    auto state=[device newRenderPipelineStateWithMeshDescriptor:p options:MTLPipelineOptionNone reflection:nil error:&error];
    if (error) NSLog(@"%@",error);
    CHECK(state && !error && state.supportIndirectCommandBuffers && state.maxTotalThreadsPerObjectThreadgroup==1 &&
          state.maxTotalThreadsPerMeshThreadgroup==trace.vertices &&
          state.maxTotalThreadgroupsPerMeshGrid==trace.vertices/3);
    auto d=(xMetalDevice *)device;
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
    td.usage=MTLTextureUsageRenderTarget;
    td.storageMode=MTLStorageModeShared;
    auto pass=[xMetalRenderPassDescriptor new];
    pass.colorTexture=[d newTextureWithDescriptor:td];
    pass.loadAction=MTLLoadActionClear;
    pass.storeAction=MTLStoreActionStore;
    CHECK(pass.colorTexture);
    trace.mesh=true;
    trace.green=green;
    auto q=[d newCommandQueue];
    const MTLSize one={1,1,1},threads={trace.vertices,1,1};
    for (unsigned i=0;i<13;++i) @autoreleasepool {
        const bool valid=i<3 || (i>=7 && i<=10);
        const uint32_t outer=i==7 ? 3 : i==8 ? 2 : 1;
        trace.groups=outer*state.maxTotalThreadgroupsPerMeshGrid;
        auto cmd=i==1 ? [q commandBufferWithUnretainedReferences] : [q commandBuffer];
        auto args=[device newBufferWithLength:32 options:MTLResourceStorageModeShared];
        auto grid=static_cast<uint32_t *>(args.contents)+1;
        grid[0]=i==3 ? 129 : outer;
        grid[1]=grid[2]=1;
        id<MTLRenderCommandEncoder> enc=(id)[cmd renderCommandEncoderWithDescriptor:pass];
        CHECK(enc);
        [enc setRenderPipelineState:state];
        if (i==1) [enc drawMeshThreads:one threadsPerObjectThreadgroup:one threadsPerMeshThreadgroup:threads];
        else if (i==2 || i==3 || i==4 || i==8)
            [enc drawMeshThreadgroupsWithIndirectBuffer:args indirectBufferOffset:i==4 ? 2 : 4
                            threadsPerObjectThreadgroup:one threadsPerMeshThreadgroup:threads];
        else if (i==5) [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
        else if (i>=9) {
            auto setup=[MTLIndirectCommandBufferDescriptor new];
            setup.commandTypes=MTLIndirectCommandTypeDrawMeshThreadgroups|MTLIndirectCommandTypeDrawMeshThreads;
            setup.inheritPipelineState=i==10;
            setup.inheritBuffers=i==10;
            if (i!=10) {
                setup.maxObjectBufferBindCount=setup.maxMeshBufferBindCount=1;
                setup.maxObjectThreadgroupMemoryBindCount=1;
            }
            auto icb=[device newIndirectCommandBufferWithDescriptor:setup maxCommandCount:1 options:MTLResourceStorageModeShared];
            auto draw=[icb indirectRenderCommandAtIndex:0];
            CHECK(draw);
            if (i==10) {
                [enc setObjectBuffer:args offset:4 atIndex:0];
                [enc setMeshBuffer:args offset:8 atIndex:0];
                [draw drawMeshThreads:one threadsPerObjectThreadgroup:one threadsPerMeshThreadgroup:threads];
            } else {
                [draw setRenderPipelineState:state];
                [draw setObjectBuffer:args offset:4 atIndex:0];
                [draw setMeshBuffer:args offset:8 atIndex:0];
                [draw setObjectThreadgroupMemoryLength:16 atIndex:0];
                [draw drawMeshThreadgroups:i==12 ? MTLSizeMake(129,1,1) : one
                    threadsPerObjectThreadgroup:one threadsPerMeshThreadgroup:i==11 ? one : threads];
            }
            [enc executeCommandsInBuffer:icb withRange:NSMakeRange(0,1)];
        } else [enc drawMeshThreadgroups:MTLSizeMake(outer,1,1) threadsPerObjectThreadgroup:one
               threadsPerMeshThreadgroup:i==6 ? one : threads];
        [enc endEncoding];
        auto before=trace.host.events.submissions;
        [cmd commit];
        [cmd waitUntilCompleted];
        if (cmd.error && valid) NSLog(@"mesh draw %u %@",i,cmd.error);
        CHECK(bool(cmd.error)!=valid && !trace.generated && trace.host.events.submissions==before+(valid ? 2 : 0));
    }
    trace.mesh=false;
}

static void draw4(id<MTLDevice> d,id<MTLLibrary> lib,MTLFunctionConstantValues *constants,MeshCapture &trace)
{
    auto entry=[&](NSString *name) {
        auto e=[MTL4LibraryFunctionDescriptor new];
        e.library=lib;
        e.name=name;
        return e;
    };
    auto spec=[MTL4SpecializedFunctionDescriptor new];
    spec.functionDescriptor=entry(@"makeGrid");
    spec.constantValues=constants;
    auto p=[MTL4MeshRenderPipelineDescriptor new];
    p.supportIndirectCommandBuffers=MTL4IndirectCommandBufferSupportStateEnabled;
    p.objectFunctionDescriptor=spec;
    p.meshFunctionDescriptor=entry(@"makeTriangle");
    p.fragmentFunctionDescriptor=entry(@"meshColor");
    p.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
    NSError *error=nil;
    auto compiler=[d newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&error];
    auto state=[compiler newRenderPipelineStateWithDescriptor:p compilerTaskOptions:nil error:&error];
    if (error) NSLog(@"%@",error);
    CHECK(state && !error);
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
    td.usage=MTLTextureUsageRenderTarget;
    td.storageMode=MTLStorageModeShared;
    auto pass=[MTL4RenderPassDescriptor new];
    pass.colorAttachments[0].texture=[d newTextureWithDescriptor:td];
    pass.colorAttachments[0].loadAction=MTLLoadActionLoad;
    pass.colorAttachments[0].storeAction=MTLStoreActionStore;
    auto q=[d newMTL4CommandQueue];
    auto alloc=[d newCommandAllocator];
    auto arg=[MTL4ArgumentTableDescriptor new];
    arg.maxBufferBindCount=1;
    auto table=[d newArgumentTableWithDescriptor:arg error:&error];
    auto args=[d newBufferWithLength:32 options:MTLResourceStorageModeShared];
    auto grid=static_cast<uint32_t *>(args.contents)+1;
    grid[0]=grid[1]=grid[2]=1;
    auto set=[d newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
    [set addAllocation:args];
    [set addAllocation:pass.colorAttachments[0].texture];
    [set commit];
    CHECK(q && alloc && table && args && set && !error);
    trace.mesh=true;
    auto one=MTLSizeMake(1,1,1),three=MTLSizeMake(3,1,1);
    auto setup=[MTLIndirectCommandBufferDescriptor new];
    setup.commandTypes=MTLIndirectCommandTypeDrawMeshThreads;
    setup.inheritPipelineState=YES;
    setup.inheritBuffers=YES;
    auto icb=[d newIndirectCommandBufferWithDescriptor:setup maxCommandCount:1 options:MTLResourceStorageModeShared];
    auto draw=[icb indirectRenderCommandAtIndex:0];
    CHECK(draw);
    [draw drawMeshThreads:one threadsPerObjectThreadgroup:one threadsPerMeshThreadgroup:three];
    [set addAllocation:icb];
    [set commit];
    auto omitted=[d newBufferWithLength:32 options:MTLResourceStorageModeShared];
    auto producer=[d newBufferWithLength:16 options:MTLResourceStorageModeShared];
    auto fence=[d newFence];
    CHECK(omitted && producer && fence);
    [set addAllocation:producer];
    [set commit];
    *static_cast<uint32_t *>(producer.contents)=2;
    for (unsigned i=0;i<17;++i) @autoreleasepool {
        auto cmd=[d newCommandBuffer];
        [cmd beginCommandBufferWithAllocator:alloc];
        if (i!=3) [cmd useResidencySet:set];
        const bool partial=i==6 || i==14;
        const bool empty=i==7 || i==8 || i==15 || i==16;
        const auto copies=trace.copies,clears=trace.clears;
        grid[0]=partial || empty ? 0 : i==9 ? 129 : 1;
        grid[1]=i==10 ? 2 : 1;
        trace.groups=i==6 ? 2 : 1;
        trace.expectClear=i==7;
        pass.colorAttachments[0].loadAction=trace.expectClear ? MTLLoadActionClear : MTLLoadActionLoad;
        if (partial) {
            auto blit=[cmd computeCommandEncoder];
            [blit copyFromBuffer:producer sourceOffset:0 toBuffer:args destinationOffset:4 size:4];
            [blit endEncoding];
        }
        auto enc=[cmd renderCommandEncoderWithDescriptor:pass];
        [enc setRenderPipelineState:state];
        if (i==1) [enc waitForFence:fence beforeEncoderStages:MTLStageObject|MTLStageMesh];
        [enc barrierAfterEncoderStages:MTLStageObject beforeEncoderStages:MTLStageMesh
                     visibilityOptions:MTL4VisibilityOptionDevice];
        [table setAddress:(i==5 ? omitted : args).gpuAddress+4 atIndex:0];
        [enc setArgumentTable:table atStages:MTLRenderStageObject|MTLRenderStageMesh];
        if (i==0) [enc drawMeshThreads:one threadsPerObjectThreadgroup:one threadsPerMeshThreadgroup:three];
        else if (i==1 || i>=6) {
            // A pending write may be retired only before the first draw.
            if (i==14) [enc drawMeshThreadgroups:one threadsPerObjectThreadgroup:one threadsPerMeshThreadgroup:three];
            auto address=(i==11 ? omitted : args).gpuAddress+(i==12 ? 2 : i==13 ? 24 : 4);
            [enc drawMeshThreadgroupsWithIndirectBuffer:address threadsPerObjectThreadgroup:one
                             threadsPerMeshThreadgroup:i==15 ? one : three];
            if (i==16) [enc drawMeshThreadgroups:one threadsPerObjectThreadgroup:one threadsPerMeshThreadgroup:three];
        } else if (i>=4) [enc executeCommandsInBuffer:icb withRange:NSMakeRange(0,1)];
        else [enc drawMeshThreadgroups:one threadsPerObjectThreadgroup:one threadsPerMeshThreadgroup:three];
        [table setAddress:args.gpuAddress+64 atIndex:0];
        if (i==0) [enc updateFence:fence afterEncoderStages:MTLStageObject|MTLStageMesh];
        [enc endEncoding];
        [cmd endCommandBuffer];
        auto before=trace.host.events.submissions;
        auto options=[MTL4CommitOptions new];
        auto ready=dispatch_semaphore_create(0);
        __block NSError *result=nil;
        [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
            result=feedback.error;
            dispatch_semaphore_signal(ready);
        }];
        id<MTL4CommandBuffer> __unsafe_unretained commands[]={cmd};
        [q commit:commands count:1 options:options];
        CHECK(!dispatch_semaphore_wait(ready,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)));
        const bool rejected=i==3 || i==5 || (i>=9 && i<=15);
        const unsigned expected=rejected || i==8 ? 0 : i==7 ? 1 : i==6 ? 3 : 2;
        if (bool(result)!=rejected) NSLog(@"mesh mode %u %@",i,result);
        CHECK(bool(result)==rejected && !trace.generated && trace.host.events.submissions==before+expected);
        CHECK(trace.copies==copies+(i==6) && trace.clears==clears+(i==7));
        [alloc reset];
    }
    trace.mesh=false;
}

static void unsupported(id<MTLDevice> d,MTLMeshRenderPipelineDescriptor *p)
{
    NSError *error=nil;
    MTLRenderPipelineReflection *reflection=nil;
    CHECK(![d newRenderPipelineStateWithMeshDescriptor:p options:MTLPipelineOptionNone reflection:&reflection error:&error]);
    CHECK(!reflection && error.code==MTLLibraryErrorUnsupported);
    auto done=dispatch_semaphore_create(0);
    [d newRenderPipelineStateWithMeshDescriptor:p options:MTLPipelineOptionNone
        completionHandler:^(id<MTLRenderPipelineState> s,MTLRenderPipelineReflection *r,NSError *e) {
            CHECK(!s && !r && e.code==MTLLibraryErrorUnsupported);
            dispatch_semaphore_signal(done);
        }];
    CHECK(!dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)));
    for (id<MTLFunction> f in @[p.meshFunction,p.objectFunction]) {
        CHECK(![d newComputePipelineStateWithFunction:f error:&error] && error.code==MTLLibraryErrorUnsupported);
    }
}
static void validate(xMetalDevice *d,MeshCapture &trace,NSString *path)
{
    using namespace xmetal::air;
    auto data=[NSData dataWithContentsOfFile:path];
    auto bytes=static_cast<const uint8_t *>(data.bytes);
    std::string reason;
    auto library=Library::open(bytes,data.length,reason);
    if (!library) std::fprintf(stderr,"%s\n",reason.c_str());
    CHECK(library);
    for (auto &e:library->entries()) {
        FunctionInfo info;
        if (!library->reflect(e.name,info,reason)) std::fprintf(stderr,"%s: %s\n",e.name.c_str(),reason.c_str());
        CHECK(info.stage==e.stage);
        if (e.stage!=Stage::Mesh && e.stage!=Stage::Object) continue;
        CHECK(!library->compile(d.chipID,e.name,e.stage,0,reason));
        v2::Options opts;
        opts.localSize={1,1,1};
        CHECK(!v2::compile(bytes,data.length,e.name,opts,reason));
        std::vector<uint8_t> fake(bytes,bytes+data.length);
        auto tag=e.name+std::string("\0TYPE\1\0",7);
        auto it=std::search(fake.begin(),fake.end(),tag.begin(),tag.end());
        CHECK(it!=fake.end() && size_t(fake.end()-it)>tag.size());
        for (uint8_t type:{0,1,2,e.stage==Stage::Mesh ? 8 : 7}) {
            it[tag.size()]=type;
            CHECK(!Library::open(fake.data(),fake.size(),reason));
            CHECK(reason.find("Directory/AIR stage mismatch")!=std::string::npos);
        }
        const auto typeOffset=it-fake.begin()+tag.size();
        fake[typeOffset]=bytes[typeOffset];
        std::string kind=e.stage==Stage::Mesh ? "air.mesh_type_info" : "air.mesh_grid_properties";
        auto first=fake.begin()+e.offset;
        auto name=std::search(first,first+e.size,kind.begin(),kind.end());
        CHECK(name!=first+e.size);
        name[kind.size()-1]^=1;
        CHECK(!std::memcmp(fake.data()+typeOffset+1,"HASH",4));
        CC_SHA256(fake.data()+e.offset-20,CC_LONG((e.size+35)&~size_t(15)),fake.data()+typeOffset+7);
        auto malformed=Library::open(fake.data(),fake.size(),reason);
        CHECK(malformed && !malformed->reflect(e.name,info,reason) && info.stage==Stage::Invalid);
    }
    for (uint32_t green:{0u,1u}) {
        auto p=MeshCompiler::compile(d.chipID,*library,"makeGrid",{{{},3,ConstantType::Bool,green}},"makeTriangle",{},reason);
        if (!p) std::fprintf(stderr,"mesh: %s\n",reason.c_str());
        CHECK(p && p->payload[green]==0x3f800000 && !p->payload[!green] && !p->payload[2] && p->payload[3]==0x3f800000);
        CHECK(sm8850gpu::compute::elementWidth(*p->compute)==16);
        const auto &cs=p->compute->binary();
        const auto *start=reinterpret_cast<const uint8_t *>(cs.code);
        if (green) CHECK(trace.code.size()==cs.code_bytes && !std::memcmp(trace.code.data(),start,cs.code_bytes));
        else trace.code.assign(start,start+cs.code_bytes);
        auto fs=library->compile(d.chipID,"meshColor",Stage::Fragment,0,reason);
        if (!fs) std::fprintf(stderr,"fragment: %s\n",reason.c_str());
        CHECK(fs && p->vertex->connects(*fs) && sm8850gpu::draw::supports(p->vertex->binary(),fs->binary()));
    }
    CHECK(!MeshCompiler::compile(d.chipID,*library,"makeGrid",{},"makeTriangle",{},reason));
    auto pair=MeshCompiler::compile(d.chipID,*library,"makePair",{},"makeQuads",{},reason);
    if (!pair) std::fprintf(stderr,"quads: %s\n",reason.c_str());
    CHECK(pair && pair->vertices==6 && pair->groups==2);
    const auto &quadCode=pair->compute->binary();
    const auto *quadStart=reinterpret_cast<const uint8_t *>(quadCode.code);
    trace.quads.assign(quadStart,quadStart+quadCode.code_bytes);
    auto code=library->compileDirectBuffers(d.chipID,"plus17",{},reason);
    CHECK(code);
    const auto *p=reinterpret_cast<const uint8_t *>(code->binary().code);
    trace.kernel.assign(p,p+code->binary().code_bytes);
}
#endif

int main(int argc,char **argv)
{
    CHECK(argc==2);
#ifndef XMETAL_MESH_PIXELS
    Events events;
#endif
    @autoreleasepool {
        auto path=[NSString stringWithUTF8String:argv[1]];
#ifdef XMETAL_APPLE_REFERENCE
        auto d=MTLCreateSystemDefaultDevice();
#elif defined(XMETAL_MESH_READBACK)
        NSError *openError=nil;
        auto device=[xMetalDevice openWithError:&openError];
        if (openError) NSLog(@"%@",openError);
        CHECK(device && device.chipID==0x44050a31 && device.registryID);
        id<MTLDevice> d=(id)device;
        std::printf("%s registryID=%#llx\n",d.name.UTF8String,d.registryID);
#else
        auto channel=std::make_unique<MeshCapture>(events);
        auto wire=channel.get();
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        id<MTLDevice> d=(id)[[xMetalDevice alloc] initWithSession:session];
        validate((xMetalDevice *)d,*wire,path);
#endif
        NSError *error=nil;
        auto lib=[d newLibraryWithURL:[NSURL fileURLWithPath:path] error:&error];
        CHECK(lib && !error && lib.functionNames.count==6);
        auto mesh=[lib newFunctionWithName:@"makeTriangle"];
        auto object=[lib newFunctionWithName:@"makeGrid"];
        auto frag=[lib newFunctionWithName:@"meshColor"];
        auto kernel=[lib newFunctionWithName:@"plus17"];
        CHECK(mesh.functionType==MTLFunctionTypeMesh && object.functionType==MTLFunctionTypeObject &&
              frag.functionType==MTLFunctionTypeFragment && kernel.functionType==MTLFunctionTypeKernel);
        CHECK(!mesh.vertexAttributes.count && !object.vertexAttributes.count &&
              !mesh.stageInputAttributes.count && !object.stageInputAttributes.count);
        auto c=object.functionConstantsDictionary[@"green"];
        CHECK(c && c.required && c.index==3 && c.type==MTLDataTypeBool);
        for (bool green:{false,true}) {
            auto fc=[MTLFunctionConstantValues new];
            [fc setConstantValue:&green type:MTLDataTypeBool atIndex:3];
            auto obj=[lib newFunctionWithName:@"makeGrid" constantValues:fc error:&error];
            CHECK(obj && !error && obj.functionType==MTLFunctionTypeObject && !obj.functionConstantsDictionary.count);
            auto p=[MTLMeshRenderPipelineDescriptor new];
            p.meshFunction=mesh;
            p.objectFunction=obj;
            p.fragmentFunction=frag;
            p.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
#ifdef XMETAL_MESH_PIXELS
            pixels(d,p,green);
#else
            draw(d,p,*wire,green);
            if (@available(macOS 15.0, iOS 18.0, *)) {
                p.shaderValidation=MTLShaderValidationDisabled;
                auto state=[d newRenderPipelineStateWithMeshDescriptor:p options:MTLPipelineOptionNone
                                                           reflection:nil error:&error];
                CHECK(state && !error && p.shaderValidation==MTLShaderValidationDisabled);
                p.shaderValidation=MTLShaderValidationEnabled;
                unsupported(d,p);
                p.shaderValidation=MTLShaderValidationDefault;
            }
            draw4(d,lib,fc,*wire);
            p.meshThreadgroupSizeIsMultipleOfThreadExecutionWidth=YES;
            unsupported(d,p);
#endif
        }
        auto pair=[MTLMeshRenderPipelineDescriptor new];
        pair.objectFunction=[lib newFunctionWithName:@"makePair"];
        pair.meshFunction=[lib newFunctionWithName:@"makeQuads"];
        pair.fragmentFunction=frag;
        pair.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
#ifdef XMETAL_MESH_PIXELS
        pixels(d,pair,false,true);
#else
        wire->vertices=6;
        draw(d,pair,*wire,false);
#endif
        auto state=[d newComputePipelineStateWithFunction:kernel error:&error];
        CHECK(state && !error);
        auto src=[d newBufferWithLength:256 options:MTLResourceStorageModeShared];
        auto dst=[d newBufferWithLength:256 options:MTLResourceStorageModeShared];
        CHECK(src && dst);
        for (uint32_t i=0;i<64;++i) static_cast<uint32_t *>(src.contents)[i]=i;
        auto cmd=[[d newCommandQueue] commandBuffer];
        auto enc=[cmd computeCommandEncoder];
        [enc setComputePipelineState:state];
        [enc setBuffer:src offset:0 atIndex:0];
        [enc setBuffer:dst offset:0 atIndex:1];
        [enc dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
        [enc endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(cmd.status==MTLCommandBufferStatusCompleted);
#ifdef XMETAL_MESH_PIXELS
        for (uint32_t i=0;i<64;++i) CHECK(static_cast<uint32_t *>(dst.contents)[i]==i+17);
        std::printf("PASS %s mesh/object reflection, 12288 pixels from two specializations and indexed groups, mixed kernel 64 words\n",
                    d.name.UTF8String);
#endif
    }
#ifndef XMETAL_MESH_PIXELS
    CHECK(events.submissions==71 && events.waits==71 && events.allocations==events.frees);
    std::puts("PASS mesh/object 2 payloads, 33 CS to vertex draws incl. reversed indices and child grids across Metal, Metal 4 and ICB, 16 forged stages, 4 malformed AIR, mixed kernel A840 IB");
    std::puts("PASS Metal 4 mesh partial uploads, zero-grid clear/store and load, 14 invalid indirect grids rejected without submission");
#endif
}
