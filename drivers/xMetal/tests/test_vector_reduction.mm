// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalLibrary.h"
#include "../NativeAdrenoFlexABI.hpp"
#import "../xMetalRender.h"
#import "../xMetalIOSurface.h"
#import "../NativeImage.hpp"
#import "../System/LibraryFiles.h"
#include "A840VectorReduction.hpp"
#include <xMetal/tests/A8xxRenderOracle.hpp>
#include "TimelineChannel.hpp"
#include <sys/mman.h>
#include <unistd.h>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
using xmetal::air::ReductionBounds;
namespace cs=sm8850gpu::compute;

@interface xMetalDevice (ReductionTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalComputePipelineState (ReductionTest)
- (const xmetal::air::Shader *)programForThreads:(MTLSize)threads;
@end
@interface xMetalRenderPipelineState (ReductionTest)
- (const xmetal::air::Shader *)vertex;
- (const xmetal::air::Shader *)fragment;
@end
@interface xMetalCommandBuffer (ReductionTest)
- (const char *)failureStage;
@end

namespace {
constexpr MTLPixelFormat format=MTLPixelFormatRGBA16Float;
constexpr unsigned uniformOffset=16, partialOffset=64;
constexpr uint64_t address(const uint32_t *p) { return p[0]|(uint64_t(p[1]&0x1ffff)<<32); }

struct PoolChannel final : Channel {
    TimelineChannel timeline;
    uint64_t imported=0;
    bool stage=false;
    bool concurrentWait() const override { return true; }
    IOReturn map(uint32_t t,void **p,uint64_t *n) override { return timeline.map(t,p,n); }
    IOReturn unmap(uint32_t t,void *p) override { return timeline.unmap(t,p); }
    IOReturn close() override { CHECK(!imported); return timeline.close(); }
    IOReturn call(uint32_t method,const void *in,size_t n,void *out,size_t bytes) override {
        constexpr uint64_t handle=UINT64_C(0x100000001);
        if (method==NativeAdrenoMethodBoImport) {
            CHECK(!imported && n==sizeof(NativeAdrenoAbiBoImport) && bytes==sizeof(NativeAdrenoAbiBoAllocReply));
            const auto &arg=*static_cast<const NativeAdrenoAbiBoImport *>(in);
            CHECK(arg.address && !(arg.address%4096) && arg.bytes && !(arg.bytes%4096));
            if (stage) return kIOReturnNotPermitted;
            imported=arg.address;
            *static_cast<NativeAdrenoAbiBoAllocReply *>(out)={handle};
            return kIOReturnSuccess;
        }
        if (method==NativeAdrenoMethodBoMap && static_cast<const NativeAdrenoAbiBoMap *>(in)->handle==handle) {
            const auto &arg=*static_cast<const NativeAdrenoAbiBoMap *>(in);
            CHECK(imported && arg.permissions==3 && arg.writeback==1 && arg.shareability==3 &&
                  arg.reserved==xmetal::driver::abi::MapRequireWritableCoherentImport && arg.iova && !(arg.iova%4096));
            *static_cast<NativeAdrenoAbiBoMapReply *>(out)={arg.iova};
            return kIOReturnSuccess;
        }
        if (method==NativeAdrenoMethodBoFree && static_cast<const NativeAdrenoAbiBoFree *>(in)->handle==handle) {
            CHECK(imported);
            imported=0;
            return kIOReturnSuccess;
        }
        return timeline.call(method,in,n,out,bytes);
    }
};

// A real QuartzCore draw consumes the same bytes the first reduction
// overwrites. Only the BO roles and operation positions model the trace.
static void recordPoolReaders(xMetalDevice *device,xMetalLibrary *lib,xMetalCommandBuffer *cmd,
                              xMetalBuffer *pool,xMetalTexture *image,unsigned operations,
                              bool discardSource,bool storeSideOutput)
{
    auto desc=[MTLRenderPipelineDescriptor new];
    desc.colorAttachments[0].pixelFormat=format;
    desc.vertexDescriptor=[MTLVertexDescriptor vertexDescriptor];
    for (unsigned i=0;i<4;++i) {
        auto a=desc.vertexDescriptor.attributes[i];
        a.bufferIndex=1;
        a.offset=i ? (i+1)*8 : 0;
        a.format=!i ? MTLVertexFormatFloat4 : i!=3 ? MTLVertexFormatFloat2 : MTLVertexFormatHalf4;
    }
    desc.vertexDescriptor.layouts[1].stride=48;
    auto vs=[lib newFunctionWithName:@"std_vert1_lph"];
    auto fs=[lib newFunctionWithName:storeSideOutput ? @"inplace_copy_lph" : @"simple_rim_lph"];
    NSError *err=nil;
    auto state=[device newRenderPipelineStateWithDescriptor:desc vertexFunction:vs fragmentFunction:fs error:&err];
    CHECK(state && !err);
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:64 height:64 mipmapped:NO];
    td.storageMode=MTLStorageModeShared;
    td.usage=MTLTextureUsageRenderTarget;
    auto background=[device newTextureWithDescriptor:td];
    auto target=[device newTextureWithDescriptor:td];
    MTLTextureDescriptor *other=[td copy];
    other.storageMode=MTLStorageModePrivate;
    other.usage=MTLTextureUsageShaderRead|MTLTextureUsageRenderTarget;
    auto preserved=discardSource ? [device newTextureWithDescriptor:other] : nil;
    td.usage=storeSideOutput ? MTLTextureUsageShaderWrite : MTLTextureUsageShaderRead;
    auto sample=[device newTextureWithDescriptor:td];
    auto uniforms=[device newBufferWithLength:8192 options:MTLResourceStorageModeShared];
    auto sampler=[device newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
    auto fence=[device newFence];
    CHECK(target && background && sample && uniforms && sampler && fence);
    std::memset(uniforms.contents,0,uniforms.length);
    for (unsigned i=0;i<operations;++i) {
        auto pass=[xMetalRenderPassDescriptor new];
        pass.colorTexture=i==87 ? target : background;
        pass.loadAction=i==87 ? MTLLoadActionLoad : MTLLoadActionClear;
        pass.storeAction=MTLStoreActionStore;
        if (discardSource && i==88) {
            // A later discarded source in this segment must still invalidate
            // the entire command, even after finding a legitimate pool reader.
            CHECK(preserved && image.width==preserved.width);
            pass.colorTexture=image;
            pass.storeAction=MTLStoreActionDontCare;
            pass.secondaryColorTexture=preserved;
            pass.secondaryLoadAction=MTLLoadActionClear;
            pass.secondaryStoreAction=MTLStoreActionStore;
        }
        if (i==87) pass.executionMode=operations==94 && !storeSideOutput ? xMetalRenderModeGmem : xMetalRenderModeSysmem;
        auto render=[cmd renderCommandEncoderWithDescriptor:pass];
        CHECK(render);
        if (i==85) [render updateFence:fence afterStages:MTLRenderStageFragment];
        if (i==86) [render waitForFence:fence beforeStages:MTLRenderStageVertex];
        if (i==87) {
            [render setRenderPipelineState:state];
            [render setVertexBuffer:pool offset:partialOffset atIndex:1];
            for (auto u:state.vertex->interpolated().buffers)
                [render setVertexBuffer:uniforms offset:0 atIndex:u.index];
            const auto &f=state.fragment->interpolated();
            for (auto u:f.buffers) [render setFragmentBuffer:uniforms offset:0 atIndex:u.index];
            if (storeSideOutput) [render setFragmentTexture:sample atIndex:f.storageIndex];
            for (unsigned j=0;j<f.sampleCount();++j) {
                const auto slot=f.sample(j);
                [render setFragmentTexture:sample atIndex:slot.textureIndex];
                if (!slot.inlineSampler.enabled) [render setFragmentSamplerState:sampler atIndex:slot.samplerIndex];
            }
            [render drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
        }
        [render endEncoding];
    }
}

struct Expected {
    ReductionBounds bounds{};
    uint64_t pool=0, result=0;
    uint32_t gx=0,gy=0,lanes=0,seen=0;
    uint64_t producer=0, multisampleStore=0;
    bool halfResolve=false;
    unsigned passes=0, poolReaders=0;
    bool staged=false, copy=false, longBatch=false, multipleStores=false;
    xmetal::a8xx::ImageView view{};
    const xmetal::air::Shader *programs[2]{};
    void inspect(HostChannel &h,const NativeAdrenoAbiSubmitBuffer &ib) {
        using Frame=cs::VectorImage;
        if (passes<poolReaders) {
            CHECK(!seen && ib.bytes && h.translate(ib.iova,ib.bytes,1));
            ++passes;
            return;
        }
        if (producer && (longBatch ? passes<130 || seen==2 : !passes || (copy && passes==1))) {
            const auto *p=reinterpret_cast<const uint32_t *>(h.translate(ib.iova,ib.bytes,1));
            constexpr auto common=sm8850gpu::context::commonWords;
            a8xx_test::PassTrace trace;
            CHECK(ib.bytes>common*4 && trace.decode(p+common,ib.bytes/4-common,halfResolve));
            if (halfResolve) {
                // RGBA16F must resolve by averaging floating-point samples.
                // StoreAndResolve must additionally keep the original MSAA image.
                CHECK(trace.msaa==1 && trace.clears==trace.starts && trace.blits.size()==trace.starts);
                CHECK(trace.stores==(multisampleStore ? trace.starts : 0));
                unsigned tile=0;
                for (const auto &b:trace.blits) {
                    CHECK(b.tile==++tile && b.base==producer && b.base==view.pixels);
                    CHECK(b.pitch==view.layout.rowBytes/64 && b.dst==view.dst2D);
                    CHECK(b.src==0x544262 && b.output==0xf311 && b.rb==0x3f16200 && b.gras==b.rb);
                    CHECK(b.size==(uint32_t(bounds.end[0])|(uint32_t(bounds.end[1])<<15)));
                }
                for (const auto &op:trace.transfers) if (!(op.operation&3))
                    CHECK(multisampleStore && op.base==multisampleStore && ((op.system>>3)&3)==1);
                ++passes;
                return;
            }
            CHECK(trace.blits.empty() && trace.stores);
            if (multipleStores) {
                CHECK(trace.stores>=2 && trace.clears && std::any_of(trace.transfers.begin(),trace.transfers.end(),[&](auto &op) {
                    return !(op.operation&3) && op.base==producer;
                }));
            }
            else if (!passes || longBatch) CHECK(trace.clears && trace.transfers.back().base==producer);
            else CHECK(trace.loads && trace.transfers.front().base==producer && trace.transfers.back().base==view.pixels);
            ++passes;
            return;
        }
        if (producer && passes==1 && bounds.level) {
            const auto *p=reinterpret_cast<const uint32_t *>(h.translate(ib.iova,ib.bytes,1));
            unsigned generated=0;
            for (unsigned i=0;i<ib.bytes/4;) {
                const auto header=p[i++], type=header>>28, n=header&(type==4?127:16383);
                CHECK((type==4 || type==7) && i+n<=ib.bytes/4);
                if (type==4 && ((header>>8)&0x3ffff)==0x8c17) {
                    CHECK(n==4 && (p[i]&255)==98);
                    if (++generated==bounds.level) CHECK(address(p+i+1)==view.pixels);
                }
                i+=n;
            }
            CHECK(generated==3);
            ++passes;
            return;
        }
        CHECK(seen<2 && ib.bytes==sizeof(Frame::commands));
        const bool first=!seen;
        const auto &r=programs[seen++]->binary();
        const auto &code=h.program(ib,0xa9b3);
        CHECK(r.code_bytes<=code.bytes && !std::memcmp(code.data,r.code,r.code_bytes));
        const auto &t=h.bo(ib.handle-1);
        CHECK(t.permissions==1 && t.bytes>=sizeof(Frame::descriptors));
        const auto *data=static_cast<const uint32_t *>(t.data), *uav=data+Frame::uavs;
        CHECK(address(uav)==t.va+4*Frame::bounds && uav[2]==5);
        CHECK(!std::memcmp(data+Frame::bounds,&bounds,sizeof(bounds)));
        const auto *cmd=static_cast<const uint32_t *>(h.bo(ib.handle).data), *end=cmd+ib.bytes/4;
        const auto *body=(size_t(end-cmd)>=sm8850gpu::context::prefixWords &&
            !std::memcmp(cmd,sm8850gpu::context::prefix.data(),sm8850gpu::context::commonWords*4))
            ? cmd+sm8850gpu::context::prefixWords : cmd;
        const auto *grid=std::find(body,end,cs::detail::pkt4(0xa9d4,12));
        const auto *base=std::find(body,end,cs::detail::pkt4(0xa9f8,2));
        const auto *ctl=std::find(body,end,cs::detail::pkt4(0xa9b0,2));
        const auto *ubo=std::find(body,end,sm8850gpu::pkt7(0x34,7));
        CHECK(end-grid>=18 && end-base>=3 && end-ctl>=3 && address(base+1)==t.va+4*Frame::uavs);
        CHECK(ctl[2]==(r.shared_bytes>2048?(r.shared_bytes-1)/1024:1));
        CHECK(grid[13]==sm8850gpu::pkt7(0x33,4) && grid[15]==grid[9] && grid[16]==grid[10] && grid[17]==1);
        if (first) {
            CHECK(std::equal(view.sampled.begin(),view.sampled.end(),data));
            CHECK(grid[9]==gx && grid[10]==gy && grid[2]==gx*64 && grid[4]==gy*4);
            CHECK(end-ubo>=8 && !ubo[4] && !ubo[5] && address(ubo+6)==t.va+4*Frame::grid && ubo[7]>>17==4);
            CHECK(data[Frame::grid]==gx && data[Frame::grid+1]==gy && data[Frame::grid+2]==1);
        } else {
            CHECK(ubo==end && grid[9]==1 && grid[10]==1 && grid[2]==lanes && grid[4]==1);
            CHECK(address(uav+32)==pool+result && uav[34]==4);
        }
        CHECK(address(uav+16)==pool+partialOffset && uav[18]==4*gx*gy);
        if (staged) {
            auto *bytes=h.translate(pool,result+16,3);
            CHECK(!std::memcmp(bytes+uniformOffset,&bounds,sizeof(bounds)));
            if (first) bytes[partialOffset]=0xa5;
            else { CHECK(bytes[partialOffset]==0xa5); bytes[result]=0x5a; }
        }
    }
};

// Execute both unmodified functions on the Mac's Metal driver. This is a
// reference oracle only. The xMetal test above never emulates GPU execution.
void reference(NSString *path)
{
    id<MTLDevice> d=MTLCreateSystemDefaultDevice();
    NSError *error=nil;
    auto lib=[d newLibraryWithURL:[NSURL fileURLWithPath:path] error:&error];
    CHECK(lib && !error);
    auto first=[d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"compute_average_luma"] error:&error];
    auto second=[d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"compute_sum_luma"] error:&error];
    CHECK(first && second && !error);
    auto q=[d newCommandQueue];
    for (unsigned height:{3u,17u,67u}) @autoreleasepool {
        constexpr unsigned width=521;
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
        td.storageMode=MTLStorageModeShared;
        td.usage=MTLTextureUsageShaderRead;
        auto t=[d newTextureWithDescriptor:td];
        std::vector<__fp16> pixels(width*height*4);
        float expected[4]{};
        for (unsigned y=0;y<height;++y) for (unsigned x=0;x<width;++x) for (unsigned c=0;c<4;++c) {
            const float v=c==3?1.0f:float((x+3*y+c)%8)*0.125f;
            pixels[(y*width+x)*4+c]=v;
            if (x>=3 && y>=1 && x<width-1) expected[c]+=v;
        }
        [t replaceRegion:MTLRegionMake2D(0,0,width,height) mipmapLevel:0 withBytes:pixels.data() bytesPerRow:width*8];
        const unsigned gx=2,gy=(height+2)/4,count=gx*gy,lanes=count<=8?1:4;
        ReductionBounds b{{3,1},{width-1,uint16_t(height)},(count+lanes-1)/lanes,count,1,0,{}};
        auto buf=[d newBufferWithLength:4096 options:MTLResourceStorageModeShared];
        std::memset(buf.contents,0x5a,buf.length);
        std::memcpy(static_cast<uint8_t *>(buf.contents)+uniformOffset,&b,sizeof(b));
        auto command=[q commandBuffer];
        auto e=[command computeCommandEncoderWithDispatchType:MTLDispatchTypeSerial];
        [e setComputePipelineState:first];
        [e setTexture:t atIndex:0];
        [e setBuffer:buf offset:uniformOffset atIndex:0];
        [e setBuffer:buf offset:partialOffset atIndex:2];
        [e setThreadgroupMemoryLength:4096 atIndex:0];
        [e dispatchThreadgroups:MTLSizeMake(gx,gy,1) threadsPerThreadgroup:MTLSizeMake(64,4,1)];
        [e setComputePipelineState:second];
        [e setBuffer:buf offset:partialOffset atIndex:1];
        [e setBuffer:buf offset:2048 atIndex:2];
        [e setThreadgroupMemoryLength:16*lanes atIndex:0];
        [e dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(lanes,1,1)];
        [e endEncoding];
        [command commit];
        [command waitUntilCompleted];
        CHECK(command.status==MTLCommandBufferStatusCompleted && !command.error);
        auto *p=static_cast<const uint8_t *>(buf.contents);
        CHECK(!std::memcmp(p+2048,expected,sizeof(expected)) && !std::memcmp(p+uniformOffset,&b,sizeof(b)));
        CHECK(p[partialOffset-1]==0x5a && p[partialOffset+count*16]==0x5a && p[2047]==0x5a && p[2064]==0x5a);
    }
    std::printf("PASS macOS %s, 3 QuartzCore two-pass RGBA sums, odd extents, offset pool and guards\n",d.name.UTF8String);
}
}

int main(int argc,char **argv)
{
    @autoreleasepool {
        CHECK(argc==2 || argc==3);
        if (argc==3 && !strcmp(argv[2],"--apple")) { reference(@(argv[1])); return 0; }
        auto ch=std::make_unique<PoolChannel>();
        auto *imports=ch.get();
        auto *trace=&ch->timeline;
        trace->host.params.flags|=NativeAdrenoParamsImportRwCoherent;
        Expected want;
        trace->host.device.va_size=64u<<20;
        trace->host.params.max_bo_bytes=16u<<20; // Include the 8,192-row, four-level test image.
        trace->allow(144);
        trace->inspect=[&](auto &h,const auto &ib){want.inspect(h,ib);};
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(ch),session));
        auto d=[[xMetalDevice alloc] initWithSession:session];
        auto q=[d newCommandQueue];
        NSError *error=nil;
        auto lib=[d newLibraryWithFile:@(argv[1]) error:&error];
        CHECK(lib && !error);
        auto make=[&](NSString *name) {
            auto fn=[lib newFunctionWithName:name];
            auto desc=[MTLComputePipelineDescriptor new];
            desc.label=[@"com.apple.coreanimation." stringByAppendingString:name];
            desc.computeFunction=(id)fn;
            NSError *err=nil;
            auto p=[d newComputePipelineStateWithDescriptor:desc error:&err];
            if (err) std::fprintf(stderr,"%s\n",err.localizedDescription.UTF8String);
            CHECK(fn && p && !err && [p.label isEqual:desc.label]);
            CHECK(p.threadExecutionWidth==64 && p.maxTotalThreadsPerThreadgroup==256 && !p.staticThreadgroupMemoryLength);
            desc.requiredThreadsPerThreadgroup=MTLSizeMake(7,2,1);
            CHECK(![d newComputePipelineStateWithDescriptor:desc error:&err] && err);
            return p;
        };
        auto first=make(@"compute_average_luma"),second=make(@"compute_sum_luma");
        enum Pool { Owned, Heap, Direct, Staged, ShortHeap, ShortConstants, Clobber, Overlap, ReadOnly };
        const size_t page=getpagesize(),span=ReadOnly*page;
        auto *pages=static_cast<uint8_t *>(mmap(nullptr,span,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANON,-1,0));
        CHECK(pages!=MAP_FAILED);
        // The luma source may be either output of a multi-target pass, a
        // color stored alongside depth, or the single-sample MSAA resolve.
        constexpr unsigned mrt0=12, mrt1=13, depth=14, resolve=15, both=16;
        constexpr unsigned war=17, warDiscard=18, warStale=19, warStorage=20;
        constexpr unsigned valid=21, owned=valid+14;
        for (bool split:{false,true}) for (unsigned attempt=0;attempt<owned+ReadOnly;++attempt) @autoreleasepool {
            const auto mode=attempt<owned?Owned:Pool(attempt-owned+1);
            if (split && mode==ReadOnly) continue; // The page is still read-only from the first run.
            const auto bad=attempt<valid || mode!=Owned?0:attempt-valid+1;
            // A synthetic 135-op command exercises the 128-IB boundary, then
            // the two real QuartzCore kernels at indices 130 and 131. The
            // invalid twin consumes its own pending output as CPU bounds.
            const bool longBatch=split && (attempt==9 || bad==12);
            const bool discarded=bad==13 || bad==14;
            const bool multiTarget=attempt==mrt0 || attempt==mrt1 || discarded;
            const bool secondary=attempt==mrt1 || bad==14;
            const bool msaa=attempt==resolve || attempt==both;
            const bool shared=attempt==10, copy=attempt==11, single=longBatch || discarded || (attempt>=9 && attempt<valid);
            const bool poolReader=attempt>=war && attempt<=warStorage;
            const bool rejected=bad || mode>=ShortHeap || (poolReader && attempt!=war && attempt!=warStorage);
            const unsigned lanes=bad || single || mode!=Owned?2:1u<<attempt;
            const unsigned level=single?0:(bad || mode!=Owned)?1:attempt%4;
            const unsigned height=bad?64:std::max(64u,(lanes*8)*4);
            const unsigned width=attempt%2?128:64;
            auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:YES];
            td.usage=MTLTextureUsageShaderRead|MTLTextureUsageRenderTarget;
            td.storageMode=shared?MTLStorageModeShared:MTLStorageModePrivate;
            td.mipmapLevelCount=single?1:4;
            auto t=[d newTextureWithDescriptor:td];
            auto target=copy?[d newTextureWithDescriptor:td]:t;
            auto view=[target newTextureViewWithPixelFormat:format textureType:MTLTextureType2D
                                                levels:NSMakeRange(level,1) slices:NSMakeRange(0,1)];
            if (!t || !view) std::fprintf(stderr,"case %u: %ux%u level %u, allocation %d, view %d\n",
                                         attempt,width,height,level,!!t,!!view);
            CHECK(t && view && view.width==(width>>level) && view.height==(height>>level));
            want={};
            want.copy=copy;
            want.longBatch=longBatch;
            want.multipleStores=multiTarget;
            want.halfResolve=msaa;
            xmetal::a8xx::ImageSpec base{};
            xmetal::a8xx::ImageLayout layout{};
            CHECK(colorSurface(t,base,layout));
            auto sampled=base;
            sampled.usage|=xmetal::a8xx::Sampled;
            sampled.baseLevel=level;
            CHECK(xmetal::a8xx::bindImage(sampled,view.backing->gpuAddress(),view.backing->allocatedSize(),want.view));
            want.gx=1;
            want.gy=uint32_t(view.height)/4;
            want.lanes=lanes;
            want.result=partialOffset+16*want.gy;
            const size_t length=want.result+16;
            xMetalBuffer *pool=nil;
            imports->stage=mode==Staged || mode==Clobber;
            if (mode==Owned) pool=[d newBufferWithLength:length options:MTLResourceStorageModeShared];
            else if (mode==Heap || mode==ShortHeap || mode==ShortConstants) {
                auto desc=[MTLHeapDescriptor new];
                desc.storageMode=MTLStorageModeShared;
                desc.hazardTrackingMode=MTLHazardTrackingModeTracked;
                desc.size=page;
                auto heap=[d newHeapWithDescriptor:desc];
                pool=[heap newBufferWithLength:length-(mode==ShortHeap) options:0];
            } else {
                CHECK(length<=page);
                pool=[d newBufferWithBytesNoCopy:pages+(mode-1)*page length:page options:0 deallocator:nil];
            }
            CHECK(pool && pool.contents);
            if (mode!=Owned) {
                want.staged=imports->stage;
                if (want.staged) CHECK(!imports->imported && pool.backing->contents()!=pool.contents);
                else CHECK(imports->imported==uintptr_t(pool.contents) && !pool.backing->contents());
            }
            want.pool=pool.gpuAddress;
            want.bounds={{0,0},{uint16_t(view.width),uint16_t(view.height)},(want.gy+lanes-1)/lanes,want.gy,1,uint8_t(level),{}};
            if (bad==1) ++want.bounds.end[0];
            if (bad==2) ++want.bounds.iterations;
            if (bad==3) want.bounds.count=UINT32_MAX;
            if (bad==4) want.bounds.end[1]=0;
            auto *bytes=static_cast<uint8_t *>(pool.contents);
            std::memset(bytes,0,pool.length);
            const auto start=trace->snapshot();
            auto command=attempt%2 && !poolReader?[q commandBufferWithUnretainedReferences]:[q commandBuffer];
            if (poolReader) {
                want.poolReaders=split?101u:94u;
                recordPoolReaders(d,lib,command,pool,t,want.poolReaders,attempt==warDiscard,attempt==warStorage);
                trace->onSubmit=[&] {
                    const unsigned i=trace->events.waits-start.waits;
                    const unsigned sizes[]={86,want.poolReaders-86,1,1};
                    CHECK(!rejected && trace->jobs.empty() && i<std::size(sizes) &&
                          trace->host.batch.buffer_count==sizes[i]);
                };
            }
            if (longBatch) trace->onSubmit=[&] {
                constexpr unsigned sizes[]={128,2,1,4};
                const auto i=trace->events.waits-start.waits;
                CHECK(!rejected && trace->jobs.empty() && i<std::size(sizes) &&
                      trace->host.batch.buffer_count==sizes[i]);
            };
            if (mode==Clobber) {
                auto blit=[command blitCommandEncoder];
                [blit fillBuffer:pool range:NSMakeRange(uniformOffset,4) value:0];
                [blit endEncoding];
            }
            xMetalTexture *extra=nil;
            if (multiTarget || msaa || attempt==depth) {
                MTLTextureDescriptor *other=[td copy];
                if (msaa || attempt==depth) other.usage=MTLTextureUsageRenderTarget;
                if (msaa) {
                    other.textureType=MTLTextureType2DMultisample;
                    other.sampleCount=2;
                    if (attempt==resolve) other.storageMode=MTLStorageModeMemoryless;
                }
                if (attempt==depth) {
                    other.pixelFormat=MTLPixelFormatDepth32Float;
                    other.storageMode=MTLStorageModeMemoryless;
                }
                extra=[d newTextureWithDescriptor:other];
                CHECK(extra);
                if (attempt==both) {
                    xmetal::a8xx::ImageSpec spec{};
                    xmetal::a8xx::ImageLayout ms{};
                    CHECK(attachmentSurface(extra,spec,ms) && spec.samples==2 && spec.usage==xmetal::a8xx::Color);
                    want.multisampleStore=extra.backing->gpuAddress()+ms.pixelOffset;
                }
            }
            auto clear=[&] {
                if (extra) {
                    auto p=[xMetalRenderPassDescriptor new];
                    p.colorTexture=secondary || msaa ? extra : t;
                    p.loadAction=MTLLoadActionClear;
                    p.storeAction=bad==13 ? MTLStoreActionDontCare : MTLStoreActionStore;
                    if (multiTarget) {
                        [p setColorTexture:secondary?t:extra resolveTexture:nil loadAction:MTLLoadActionClear
                               storeAction:bad==14?MTLStoreActionDontCare:MTLStoreActionStore
                                clearColor:MTLClearColorMake(0,0,0,1) atIndex:1];
                    } else if (msaa) {
                        p.resolveTexture=t;
                        p.storeAction=attempt==both ? MTLStoreActionStoreAndMultisampleResolve :
                                                      MTLStoreActionMultisampleResolve;
                    } else {
                        p.depthTexture=extra;
                        p.depthLoadAction=MTLLoadActionClear;
                        p.depthStoreAction=MTLStoreActionDontCare;
                    }
                    auto e=[command renderCommandEncoderWithDescriptor:p];
                    CHECK(e);
                    [e endEncoding];
                    return;
                }
                auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
                if (!attempt) {
                    pass.renderTargetWidth=want.bounds.end[0]=width/2;
                    pass.renderTargetHeight=height;
                }
                pass.colorAttachments[0].loadAction=MTLLoadActionClear;
                pass.colorAttachments[0].storeAction=MTLStoreActionStore;
                auto render=[command renderCommandEncoderWithDescriptor:pass colorTexture:t];
                CHECK(render);
                [render endEncoding];
            };
            if (!poolReader && (attempt<3 || single || bad)) {
                xmetal::a8xx::ImageView image{};
                CHECK(bindImage(base,t.backing->gpuAddress(),t.backing->length(),image));
                want.producer=image.pixels;
                for (unsigned i=0;i<(longBatch?130u:1u);++i) clear();
                if (level || copy) {
                    auto blit=[command blitCommandEncoder];
                    CHECK(blit);
                    if (copy) [blit copyFromTexture:t toTexture:target];
                    else [blit generateMipmapsForTexture:t];
                    [blit endEncoding];
                }
            }
            auto e=[command computeCommandEncoderWithDispatchType:MTLDispatchTypeSerial];
            const auto s1=MTLSizeMake(64,4,1),s2=MTLSizeMake(bad==5?3:lanes,1,1);
            want.programs[0]=[first programForThreads:s1];
            want.programs[1]=[second programForThreads:s2];
            [e setComputePipelineState:first];
            [e setTexture:bad==6?t:view atIndex:0];
            [e setBuffer:pool offset:mode==ShortConstants?pool.length-16:uniformOffset atIndex:0];
            [e setBuffer:pool offset:bad==7?uniformOffset:partialOffset atIndex:2];
            [e setThreadgroupMemoryLength:bad==8?4080:4096 atIndex:0];
            [e dispatchThreadgroups:MTLSizeMake(want.gx,want.gy+(bad==9),1) threadsPerThreadgroup:s1];
            if (split) {
                [e endEncoding];
                e=[command computeCommandEncoderWithDispatchType:MTLDispatchTypeSerial];
                [e setBuffer:pool offset:uniformOffset atIndex:0];
            }
            [e setComputePipelineState:second];
            [e setBuffer:pool offset:bad==10?partialOffset+4:partialOffset atIndex:1];
            [e setBuffer:pool offset:(bad==11 || mode==Overlap)?partialOffset:want.result atIndex:2];
            if (bad==12 || attempt==warStale) [e setBuffer:pool offset:partialOffset atIndex:0];
            [e setThreadgroupMemoryLength:16*lanes atIndex:0];
            [e dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:s2];
            [e endEncoding];
            if (longBatch) for (unsigned i=0;i<3;++i) clear();
            std::memcpy(bytes+uniformOffset,&want.bounds,sizeof(want.bounds));
            if (mode==ReadOnly) CHECK(!mprotect(bytes,page,PROT_READ));
            [command commit];
            [command waitUntilCompleted];
            const auto end=trace->snapshot();
            trace->onSubmit={};
            if (!rejected && command.error) std::fprintf(stderr,"case %u: %s\n",attempt,command.error.description.UTF8String);
            if (rejected) CHECK(command.status==MTLCommandBufferStatusError && command.error);
            else CHECK(command.status==MTLCommandBufferStatusCompleted && !command.error);
            if ((longBatch && rejected) || discarded || (poolReader && rejected)) {
                auto stage=[(xMetalCommandBuffer *)command failureStage];
                NSError *cause=command.error.userInfo[NSUnderlyingErrorKey];
                CHECK(stage && !std::strcmp(stage,"append") && cause.code==kIOReturnUnsupported &&
                      !command.submittedFence);
            }
            const unsigned submitted=rejected?0:(longBatch || poolReader)?4:want.producer?3u+copy:2;
            CHECK(end.submissions-start.submissions==submitted && end.waits-start.waits==submitted);
            CHECK(want.seen==(rejected?0u:2u) &&
                  want.passes==(rejected?0u:poolReader?want.poolReaders:want.producer?(longBatch?133u:1u+bool(level || copy)):0u));
            if (!rejected) CHECK(command.submittedFence==end.submissions);
            if (mode==Staged) CHECK(bytes[partialOffset]==0xa5 && bytes[want.result]==0x5a);
            CHECK(!std::memcmp(bytes+uniformOffset,&want.bounds,sizeof(want.bounds)));
            (void)pool.contents;
            (void)extra.backing;
            (void)t.backing;
            (void)view.backing;
        }
        CHECK(!imports->imported && !munmap(pages,span));
        // Boot121 backboardd regression: op=0 TextureToBuffer + op=1 VectorPartials
        // writing into a shared pool buffer, followed by a later-segment Draw reading
        // either a disjoint uniform slice OR an overlapping compute-output slice from
        // the same pool buffer.
        for (bool overlap : {false, true}) for (bool splitBeforeDraw : {false, true}) @autoreleasepool {
            auto desc=[MTLRenderPipelineDescriptor new];
            desc.colorAttachments[0].pixelFormat=format;
            desc.vertexDescriptor=[MTLVertexDescriptor vertexDescriptor];
            for (unsigned i=0;i<4;++i) {
                auto a=desc.vertexDescriptor.attributes[i];
                a.bufferIndex=1;
                a.offset=i ? (i+1)*8 : 0;
                a.format=!i ? MTLVertexFormatFloat4 : i!=3 ? MTLVertexFormatFloat2 : MTLVertexFormatHalf4;
            }
            desc.vertexDescriptor.layouts[1].stride=48;
            auto vs=[lib newFunctionWithName:@"std_vert1_lph"];
            auto fs=[lib newFunctionWithName:@"simple_rim_lph"];
            NSError *err=nil;
            auto pso=[d newRenderPipelineStateWithDescriptor:desc vertexFunction:vs fragmentFunction:fs error:&err];
            CHECK(pso && !err);
            auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:64 height:64 mipmapped:NO];
            td.storageMode=MTLStorageModeShared;
            td.usage=MTLTextureUsageShaderRead|MTLTextureUsageRenderTarget;
            auto srcTex=[d newTextureWithDescriptor:td];
            auto dstTex=[d newTextureWithDescriptor:td];
            auto midTex=[d newTextureWithDescriptor:td];
            auto sample=[d newTextureWithDescriptor:td];
            auto sampler=[d newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
            auto fence=[d newFence];
            auto pool=[d newBufferWithLength:8192 options:MTLResourceStorageModeShared];
            CHECK(srcTex && dstTex && midTex && sample && sampler && fence && pool);
            std::memset(pool.contents,0,pool.length);
            const unsigned gx=1, gy=16, lanes=2;
            const unsigned resOff=partialOffset+16*gy;
            ReductionBounds b{{0,0},{64,64},(gy+lanes-1)/lanes,gy,1,0,{}};
            std::memcpy(static_cast<uint8_t *>(pool.contents)+uniformOffset,&b,sizeof(b));
            trace->inspect=[](auto &h,const auto &ib){ CHECK(ib.bytes && h.translate(ib.iova,ib.bytes,1)); };
            trace->onSubmit={};
            const auto before=trace->snapshot();
            auto cmd=[q commandBuffer];
            // op=0: TextureToBuffer writing pool[partialOffset .. partialOffset+256)
            // op=1: VectorPartials writing pool[resOff .. resOff+16)
            auto ce=[cmd computeCommandEncoderWithDispatchType:MTLDispatchTypeSerial];
            [ce setComputePipelineState:first];
            [ce setTexture:srcTex atIndex:0];
            [ce setBuffer:pool offset:uniformOffset atIndex:0];
            [ce setBuffer:pool offset:partialOffset atIndex:2];
            [ce setThreadgroupMemoryLength:4096 atIndex:0];
            [ce dispatchThreadgroups:MTLSizeMake(gx,gy,1) threadsPerThreadgroup:MTLSizeMake(64,4,1)];
            [ce setComputePipelineState:second];
            [ce setBuffer:pool offset:partialOffset atIndex:1];
            [ce setBuffer:pool offset:resOff atIndex:2];
            [ce setThreadgroupMemoryLength:16*lanes atIndex:0];
            [ce dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(lanes,1,1)];
            [ce endEncoding];
            if (splitBeforeDraw) {
                // Force an intervening segment boundary so prior=0 < segmentStart_ (exact boot121 op=30 start=29 prior=0).
                auto p1=[xMetalRenderPassDescriptor new];
                p1.colorTexture=midTex;
                p1.loadAction=MTLLoadActionClear;
                p1.storeAction=MTLStoreActionStore;
                auto r1=[cmd renderCommandEncoderWithDescriptor:p1];
                [r1 updateFence:fence afterStages:MTLRenderStageFragment];
                [r1 endEncoding];
                auto p2=[xMetalRenderPassDescriptor new];
                p2.colorTexture=midTex;
                p2.loadAction=MTLLoadActionLoad;
                p2.storeAction=MTLStoreActionStore;
                auto r2=[cmd renderCommandEncoderWithDescriptor:p2];
                [r2 waitForFence:fence beforeStages:MTLRenderStageVertex];
                [r2 endEncoding];
            }
            auto pass=[xMetalRenderPassDescriptor new];
            pass.colorTexture=dstTex;
            pass.loadAction=MTLLoadActionClear;
            pass.storeAction=MTLStoreActionStore;
            auto re=[cmd renderCommandEncoderWithDescriptor:pass];
            CHECK(re);
            [re setRenderPipelineState:pso];
            [re setVertexBuffer:pool offset:2048 atIndex:1];
            const NSUInteger uboOffset = overlap ? partialOffset : 4096;
            for (auto u:pso.vertex->interpolated().buffers)
                [re setVertexBuffer:pool offset:uboOffset atIndex:u.index];
            const auto &fl=pso.fragment->interpolated();
            for (auto u:fl.buffers) [re setFragmentBuffer:pool offset:uboOffset atIndex:u.index];
            for (unsigned j=0;j<fl.sampleCount();++j) {
                const auto slot=fl.sample(j);
                [re setFragmentTexture:sample atIndex:slot.textureIndex];
                if (!slot.inlineSampler.enabled) [re setFragmentSamplerState:sampler atIndex:slot.samplerIndex];
            }
            [re drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            [re endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            if (cmd.error) std::fprintf(stderr,"pool-after-luma overlap=%d split=%d: %s\n",
                                        int(overlap),int(splitBeforeDraw),cmd.error.description.UTF8String);
            CHECK(cmd.status==MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
            const auto after=trace->snapshot();
            CHECK(after.submissions-before.submissions >= 3 && after.waits==after.submissions);
        }
        std::puts("PASS QuartzCore luma, 42 serial pairs across one or two encoders, 135-op command, MRT, depth, MSAA resolve, GMEM copy, mip chains, private and shared views, shared heap, direct and staged no-copy, draw reads before vector writes at ops 94/101, 43 whole-command rejections, and post-luma pool Draw (disjoint & GPU-upgraded overlapping uniforms)");
    }
}
