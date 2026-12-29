// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "xMetalRender.h"
#include "HostChannel.hpp"
#include "NativeTextureFormat.hpp"
#include "NativeImage.hpp"
#include "A840Context.hpp"
using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalCommandBuffer (Testing)
- (xMetalRenderCommandEncoder *)replayRenderPass:(MTLRenderPassDescriptor *)pass;
@end
struct Capture final:Channel {
    HostChannel host;unsigned waits=0,format42=0;explicit Capture(Events &e):host(e){host.params.max_bo_bytes=16u<<20;host.device.va_size=64u<<20;}
    IOReturn map(uint32_t t,void **a,uint64_t *n)override{return host.map(t,a,n);}
    IOReturn unmap(uint32_t t,void *a)override{return host.unmap(t,a);}
    IOReturn close()override{return host.close();}
    IOReturn call(uint32_t m,const void *in,size_t n,void *out,size_t z)override {
        if(m!=NativeAdrenoMethodWaitFence)return host.call(m,in,n,out,z);
        const auto &wait=*static_cast<const NativeAdrenoAbiWaitFence *>(in);if(wait.timeout_ns==1000)return kIOReturnTimeout;
        CHECK(host.busy);auto &bo=host.bo(host.ib.handle);auto *p=static_cast<const uint32_t *>(bo.data);
        const size_t end=host.ib.bytes/4;
        for(size_t i=0;i<end;) {
            auto h=p[i++],type=h>>28,cnt=h&(type==4?127u:16383u);CHECK((type==4||type==7)&&cnt<=end-i);
            if(type==4){auto reg=h>>8&0x3ffffu;if(reg<=0x8822 && reg+cnt>0x8822){CHECK((p[i+0x8822-reg]&255)==0x42);++format42;}}
            i+=cnt;
        }
        ++waits;++host.events.waits;host.busy=false;return kIOReturnSuccess;
    }
};
int main(int argc,const char **argv) {
    CHECK(argc==2 || argc==3);const bool descriptorsOnly=argc==3;CHECK(!descriptorsOnly || !std::strcmp(argv[2],"--descriptors-only"));Events ev;
    @autoreleasepool {
        auto wire=std::make_unique<Capture>(ev);auto *capture=wire.get();std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(wire),session));auto d=[[xMetalDevice alloc]initWithSession:std::move(session)];CHECK(d);
        CHECK(storageFormat(MTLPixelFormatRG11B10Float)==xmetal::air::TextureFormat::RG11B10Float);
        CHECK(renderFormat(MTLPixelFormatRG11B10Float)==sampledFormat(MTLPixelFormatRG11B10Float));
        CHECK(colorImageFormat(MTLPixelFormatRG11B10Float)==xmetal::a8xx::Format::RG11B10Float);
        unsigned accepted=0;
        for(auto mode:{MTLStorageModeShared,MTLStorageModePrivate})
        for(auto usage:std::initializer_list<MTLTextureUsage>{MTLTextureUsageShaderRead,MTLTextureUsageRenderTarget,MTLTextureUsageShaderRead|MTLTextureUsageRenderTarget}) {
            auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG11B10Float width:82 height:70 mipmapped:NO];
            td.storageMode=mode;CHECK(((td.resourceOptions>>4)&15)==mode);td.resourceOptions=mode==MTLStorageModePrivate?MTLResourceStorageModePrivate:MTLResourceStorageModeShared;CHECK(td.storageMode==mode);td.usage=usage;CHECK(((td.resourceOptions>>4)&15)==mode);auto t=[d newTextureWithDescriptor:td];CHECK(t && t.pixelFormat==92);
            xmetal::a8xx::ImageSpec spec{};xmetal::a8xx::ImageLayout layout{};
            if(usage&MTLTextureUsageRenderTarget)CHECK(attachmentSurface(t,spec,layout) && spec.format==xmetal::a8xx::Format::RG11B10Float && layout.bytesPerPixel==4);
            else {
                spec={colorImageFormat(t.pixelFormat),mode==MTLStorageModePrivate?xmetal::a8xx::Placement::PreferCompressed:xmetal::a8xx::Placement::Linear,82,70,xmetal::a8xx::Sampled,1,mode==MTLStorageModeShared?uint32_t(t.bytesPerRow):0u};
                CHECK(xmetal::a8xx::layoutImage(spec,layout) && layout.bytesPerPixel==4 && layout.rowBytes==t.bytesPerRow && layout.bytes<=t.allocatedSize);
            }
            ++accepted;
        }
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRG11B10Float width:82 height:70 mipmapped:NO];td.storageMode=MTLStorageModePrivate;
        for(auto usage:std::initializer_list<MTLTextureUsage>{MTLTextureUsageShaderWrite,MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite,MTLTextureUsageRenderTarget|MTLTextureUsageShaderWrite}) {td.usage=usage;CHECK(![d newTextureWithDescriptor:td]);}
        td.usage=MTLTextureUsageRenderTarget;td.storageMode=MTLStorageModeMemoryless;CHECK(![d newTextureWithDescriptor:td]);td.storageMode=MTLStorageModePrivate;td.mipmapLevelCount=2;CHECK(![d newTextureWithDescriptor:td]);td.mipmapLevelCount=1;
        td.textureType=MTLTextureType2DMultisample;td.sampleCount=4;CHECK(![d newTextureWithDescriptor:td]);td.textureType=MTLTextureType2D;td.sampleCount=1;
        td.textureType=MTLTextureType2DArray;td.arrayLength=2;CHECK(![d newTextureWithDescriptor:td]);td.textureType=MTLTextureType2D;td.arrayLength=1;
        auto buffer=[d newBufferWithLength:4096 options:MTLResourceStorageModeShared];CHECK(buffer);
        auto typed=[MTLTextureDescriptor new];typed.pixelFormat=MTLPixelFormatRG11B10Float;
        typed.textureType=MTLTextureTypeTextureBuffer;typed.width=64;typed.height=1;
        typed.usage=MTLTextureUsageShaderRead;typed.storageMode=MTLStorageModeShared;
        CHECK(![buffer newTextureWithDescriptor:typed offset:0 bytesPerRow:256]);
        if (!descriptorsOnly) {
        NSError *error=nil;auto data=[NSData dataWithContentsOfFile:@(argv[1])];CHECK(data.length);
        auto blob=dispatch_data_create(data.bytes,data.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);auto lib=[d newLibraryWithData:blob error:&error];if(!lib)std::fprintf(stderr,"library: %s\n",error.description.UTF8String);CHECK(lib);
        auto pd=[MTLRenderPipelineDescriptor new];auto vs=[lib newFunctionWithName:@"vertexMain"];auto fs=[lib newFunctionWithName:@"fragmentMain"];pd.colorAttachments[0].pixelFormat=MTLPixelFormatRG11B10Float;
        auto pipeline=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:vs fragmentFunction:fs error:&error];if(!pipeline)std::fprintf(stderr,"pipeline: %s\n",error.description.UTF8String);CHECK(pipeline);
        pd.rasterSampleCount=4;error=nil;CHECK(![d newRenderPipelineStateWithDescriptor:pd vertexFunction:vs fragmentFunction:fs error:&error] && error);pd.rasterSampleCount=1;error=nil;
        auto cp=[d newComputePipelineStateWithFunction:[lib newFunctionWithName:@"sampleMain"] error:&error];if(!cp)std::fprintf(stderr,"sample pipeline: %s\n",error.description.UTF8String);CHECK(cp);
        auto q=[d newCommandQueue];
        for(auto mode:{MTLStorageModeShared,MTLStorageModePrivate}) {
            td.storageMode=mode;td.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;auto tex=[d newTextureWithDescriptor:td];CHECK(tex);
            auto rp=[MTLRenderPassDescriptor renderPassDescriptor];rp.colorAttachments[0].texture=(id<MTLTexture>)tex;rp.colorAttachments[0].loadAction=MTLLoadActionClear;rp.colorAttachments[0].storeAction=MTLStoreActionStore;rp.colorAttachments[0].clearColor=MTLClearColorMake(4,2,.5,.125);
            auto cb=[q commandBuffer];auto enc=[cb replayRenderPass:rp];if(!enc)std::fprintf(stderr,"encoder mode=%lu: %s\n",(unsigned long)mode,cb.error.description.UTF8String);CHECK(enc);[enc setRenderPipelineState:pipeline];[enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];[enc endEncoding];[cb commit];[cb waitUntilCompleted];
            if(cb.error)std::fprintf(stderr,"render: %s\n",cb.error.description.UTF8String);CHECK(!cb.error&&cb.status==MTLCommandBufferStatusCompleted);
            auto output=[d newBufferWithLength:64 options:MTLResourceStorageModeShared];auto sample=[q commandBuffer];auto ce=[sample computeCommandEncoder];[ce setComputePipelineState:cp];[ce setTexture:tex atIndex:0];[ce setBuffer:output offset:0 atIndex:0];[ce dispatchThreads:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(1,1,1)];[ce endEncoding];[sample commit];[sample waitUntilCompleted];
            if(sample.error)std::fprintf(stderr,"sample: %s\n",sample.error.description.UTF8String);CHECK(!sample.error&&sample.status==MTLCommandBufferStatusCompleted);
        }
        CHECK(capture->format42>=2 && capture->waits>=4);
        std::printf("PASS host RG11B10: %u texture descriptors, unsupported rejects, 2 real AIR/IR3 render+sample encodings, %u MRT format 0x42 checks. Transport only; no A840 pixel emulation.\n",accepted,capture->format42);
        } else std::printf("PASS host ASan/UBSan RG11B10: %u descriptors, layout/mapping and unsupported texture rejects; shader compilation and draw deliberately outside this run.\n",accepted);
    }
    CHECK(ev.waitForClose());CHECK(ev.allocations==ev.frees && ev.maps==ev.unmaps);
}
