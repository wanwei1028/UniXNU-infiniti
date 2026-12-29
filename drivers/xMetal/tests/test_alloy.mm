// SPDX-License-Identifier: BSD-2-Clause-Patent
// Host xMetal test. The actual A840 PM4 stream is inspected. No simulated pixel result.
#import "xMetalRender.h"
#import "RecordedWork.hpp"
#include "TimelineChannel.hpp"
#include <array>
#include <map>
#include <cstdio>
#include <cstring>
#include <unistd.h>
using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (AlloyTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

namespace {
struct Trace {
    unsigned outputs=0,draws=0,ib=0;
    std::map<unsigned,uint32_t> reg;
    void inspect(HostChannel &host,uint64_t address,unsigned len,unsigned depth=0) {
        CHECK(depth<4 && len && len<=0xfffff);
        ++ib;
        auto *p=reinterpret_cast<const uint32_t *>(host.translate(address,len*4,1));
        for (unsigned i=0;i<len;) {
            const unsigned hdr=p[i++], type=hdr>>28, n=hdr&(type==4?127:16383);
            CHECK((type==4 || type==7) && n<=len-i);
            if (type==4) {
                for (unsigned j=0;j<n;++j) reg[((hdr>>8)&0x3ffff)+j]=p[i+j];
            } else if (((hdr>>16)&127)==0x3f) {
                CHECK(n==3);
                inspect(host,p[i]|(uint64_t(p[i+1])<<32),p[i+2],depth+1);
            } else if (((hdr>>16)&127)==0x38) {
                CHECK(n>=3 && reg.count(0xa98d) && reg.count(0x880c));
                CHECK(reg.at(0xa98d)==outputs && reg.at(0x880c)==outputs);
                CHECK(reg.count(0xa98b) && reg.count(0x880d));
                const uint32_t mask=(1u<<(4*outputs))-1;
                CHECK(reg.at(0xa98b)==mask && reg.at(0x880d)==mask);
                ++draws;
            }
            i+=n;
        }
    }
};
struct alignas(16) Constants {
    float color[4]={0.125f,0.25f,0.75f,1};
    float depth=0.375f;
    float padding[3]={};
};
static_assert(sizeof(Constants)==32 && offsetof(Constants,depth)==16);
enum Kind { Clear, ClearDepth, Text, Shade, TexturedRect };
struct Case {
    NSString *vs;
    NSString *fs;
    Kind kind;
    unsigned outputs;
    MTLPixelFormat color=MTLPixelFormatBGRA8Unorm;
    MTLPixelFormat ds=MTLPixelFormatInvalid;
};
xMetalTexture *texture(xMetalDevice *d,MTLPixelFormat format,bool sampled=false) {
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:64 height:64 mipmapped:NO];
    td.usage=sampled?MTLTextureUsageShaderRead:MTLTextureUsageRenderTarget;
    td.storageMode=sampled?MTLStorageModeShared:MTLStorageModePrivate;
    return [d newTextureWithDescriptor:td];
}
static void layout(MTLVertexDescriptor *v,Kind kind) {
    auto attr=[&](unsigned index,MTLVertexFormat fmt,unsigned offset){
        v.attributes[index].format=fmt;
        v.attributes[index].offset=offset;
        v.attributes[index].bufferIndex=0;
    };
    attr(0,kind==Shade?MTLVertexFormatFloat3:MTLVertexFormatFloat2,0);
    if (kind==Text || kind==TexturedRect) attr(1,MTLVertexFormatFloat2,8);
    if (kind==Text) {
        attr(2,MTLVertexFormatHalf4,16);
        attr(3,MTLVertexFormatHalf4,24);
    }
    if (kind==Shade) attr(1,MTLVertexFormatFloat3,16);
    v.layouts[0].stride=kind==Text || kind==Shade?32:kind==TexturedRect?16:8;
}
static void diagnostic(NSString *phase,NSString *name,NSError *error) {
    std::fprintf(stderr,"%s %s code=%ld reason=%s\n",phase.UTF8String,name.UTF8String,
        long(error.code),error.localizedDescription.UTF8String?:"none");
}
static bool testCase(xMetalDevice *d,xMetalLibrary *lib,Trace &trace,const Case &test) {
    auto vs=[lib newFunctionWithName:test.vs],fs=[lib newFunctionWithName:test.fs];
    if (!vs || !fs) return false;
    auto pd=[MTLRenderPipelineDescriptor new];
    auto vd=[MTLVertexDescriptor vertexDescriptor];
    layout(vd,test.kind);pd.vertexDescriptor=vd;
    for (unsigned i=0;i<test.outputs;++i) pd.colorAttachments[i].pixelFormat=test.color;
    bool stencil=test.ds==MTLPixelFormatDepth32Float_Stencil8;
    pd.depthAttachmentPixelFormat=test.ds;
    if (stencil)pd.stencilAttachmentPixelFormat=test.ds;
    NSError *err=nil;
    auto pso=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:vs fragmentFunction:fs error:&err];
    if (!pso || err) { diagnostic(@"PSO",test.fs,err);return false; }
    auto pass=[xMetalRenderPassDescriptor new];
    for (unsigned i=0;i<test.outputs;++i) {
        auto color=texture(d,test.color);CHECK(color);
        [pass setColorTexture:color resolveTexture:nil loadAction:MTLLoadActionClear storeAction:MTLStoreActionStore
               clearColor:MTLClearColorMake(0,0,0,1) atIndex:i];
    }
    xMetalDepthStencilState *state=nil;
    if (test.ds!=MTLPixelFormatInvalid) {
        auto target=texture(d,test.ds);CHECK(target);
        pass.depthTexture=target;
        pass.depthLoadAction=MTLLoadActionClear;
        pass.depthStoreAction=MTLStoreActionStore;
        pass.clearDepth=1;
        auto ds=[MTLDepthStencilDescriptor new];
        ds.depthWriteEnabled=YES;
        ds.depthCompareFunction=MTLCompareFunctionAlways;
        if (stencil) {
            pass.stencilTexture=target;
            pass.stencilLoadAction=MTLLoadActionClear;
            pass.stencilStoreAction=MTLStoreActionStore;
            pass.clearStencil=0;
            auto face=[MTLStencilDescriptor new];
            face.stencilCompareFunction=MTLCompareFunctionAlways;
            face.depthStencilPassOperation=MTLStencilOperationReplace;
            ds.frontFaceStencil=face;ds.backFaceStencil=face;
        }
        state=[d newDepthStencilStateWithDescriptor:ds];CHECK(state);
    }
    auto queue=[d newCommandQueue];
    auto command=[queue commandBuffer];
    auto enc=[command renderCommandEncoderWithDescriptor:pass];
    if (!enc) {diagnostic(@"encoder",test.fs,nil);return false;}
    trace={};trace.outputs=test.outputs;
    [enc setRenderPipelineState:pso];
    if (state)[enc setDepthStencilState:state];
    if (stencil)[enc setStencilReferenceValue:5];
    alignas(16) float vertices[24]={};
    const float pos[6]={-1,-1,3,-1,-1,3};
    for (unsigned i=0;i<3;++i)std::memcpy(vertices+i*(vd.layouts[0].stride/4),pos+i*2,8);
    auto positions=[d newBufferWithBytes:vertices length:sizeof(vertices) options:0];CHECK(positions);
    [enc setVertexBuffer:positions offset:0 atIndex:0];
    if (test.kind==Clear || test.kind==ClearDepth) {
        Constants c;
        [enc setVertexBytes:&c length:sizeof(c) atIndex:1];
        [enc setFragmentBytes:&c length:sizeof(c) atIndex:test.outputs>1?0:1];
    } else {
        alignas(16) float view[32]={};
        for (unsigned i=0;i<32;i+=16)for (unsigned j=0;j<4;++j)view[i+j*5]=1;
        [enc setVertexBytes:view length:test.kind==Shade?128:64 atIndex:1];
        if (test.kind==Shade) {
            [enc setVertexBytes:view length:112 atIndex:2];
            [enc setFragmentBytes:view length:112 atIndex:0];
        } else {
            auto input=texture(d,MTLPixelFormatRGBA8Unorm,true);
            auto sampler=[d newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
            CHECK(input && sampler);
            [enc setFragmentTexture:input atIndex:0];
            [enc setFragmentSamplerState:sampler atIndex:0];
        }
    }
    [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
    [enc endEncoding];[command commit];[command waitUntilCompleted];
    if (command.error || command.status!=MTLCommandBufferStatusCompleted || !command.submittedFence || !trace.draws) {
        diagnostic(@"draw",test.fs,command.error);return false;
    }
    std::printf("DRAW %s colors=%u colorfmt=%lu ds=%lu ib=%u draws=%u\n",test.fs.UTF8String,
                test.outputs,(unsigned long)test.color,(unsigned long)test.ds,trace.ib,trace.draws);
    return true;
}
}
int main(int argc,char **argv) {
    alarm(60);setbuf(stdout,nullptr);
    if(argc!=2)return 2;
    @autoreleasepool {
        Trace trace;
        auto ch=std::make_unique<TimelineChannel>();
        ch->host.device.va_size=128u<<20;ch->host.params.max_bo_bytes=32u<<20;
        ch->inspect=[&](HostChannel &h,const NativeAdrenoAbiSubmitBuffer &ib){trace.inspect(h,ib.iova,ib.bytes/4);};
        ch->allow(64);
        std::shared_ptr<Session> session;CHECK(!Session::open(std::move(ch),session));
        auto d=[[xMetalDevice alloc] initWithSession:session];CHECK(d);
        auto data=[NSData dataWithContentsOfFile:[NSString stringWithUTF8String:argv[1]]];CHECK(data.length==60984);
        auto open=[&](NSData *input,NSError **err){
            auto blob=dispatch_data_create(input.bytes,input.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
            return [d newLibraryWithData:blob error:err];
        };
        NSError *err=nil;
        auto lib=open(data,&err);
        if (!lib || err) {diagnostic(@"library",@"AlloyCommonLibrary",err);return 4;}
        CHECK(lib.functionNames.count==13 && ![lib newFunctionWithName:@"Clear::missing"]);
        auto truncated=[data subdataWithRange:NSMakeRange(0,data.length-1)];
        CHECK(!open(truncated,&err) && err);
        NSMutableData *bad=[data mutableCopy];
        static_cast<uint8_t *>([bad mutableBytes])[2619+64]^=1;
        CHECK(!open(bad,&err) && err);
        unsigned functions=0;
        for (NSString *name in lib.functionNames) {
            auto f=[lib newFunctionWithName:name];
            const bool vertex=[name containsString:@"_vertex"];
            if (f && f.functionType==(vertex?MTLFunctionTypeVertex:MTLFunctionTypeFragment))++functions;
            else std::fprintf(stderr,"function rejected %s\n",name.UTF8String);
        }
        std::printf("FUNCTIONS %u/13; rejected missing entry, truncated library and damaged AIR\n",functions);
        const Case cases[]={
            {@"Clear::clear_vertex",@"Clear::clear_fragment",Clear,1},
            {@"Clear::clear_vertex",@"Clear::clear_fragment",Clear,1,MTLPixelFormatBGRA8Unorm_sRGB},
            {@"Clear::clear_vertex_mrt",@"Clear::clear_fragment2",Clear,2},
            {@"Clear::clear_vertex_mrt",@"Clear::clear_fragment3",Clear,3},
            {@"Clear::clear_vertex_mrt",@"Clear::clear_fragment4",Clear,4},
            {@"Clear::clear_vertex",@"Clear::clear_depth_stencil_fragment",ClearDepth,0,MTLPixelFormatInvalid,MTLPixelFormatDepth32Float},
            {@"Clear::clear_vertex",@"Clear::clear_depth_stencil_fragment",ClearDepth,0,MTLPixelFormatInvalid,MTLPixelFormatDepth32Float_Stencil8},
            {@"ColoredText::coloredText_vertex",@"ColoredText::coloredText_fragment",Text,1},
            {@"ShadedColor::shadedColor_vertex",@"ShadedColor::shadedColor_fragment",Shade,1},
            {@"TextureRect::textureRect_vertex",@"TextureRect::textureRect_fragment",TexturedRect,1}
        };
        unsigned pass=0;
        for (const auto &test:cases) @autoreleasepool { if(testCase(d,lib,trace,test))++pass; }
        std::printf("RESULT functions=%u/13 pipelines_and_draws=%u/%zu\n",functions,pass,std::size(cases));
        return functions==13 && pass==std::size(cases)?0:5;
    }
}
