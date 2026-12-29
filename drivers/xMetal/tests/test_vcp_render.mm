// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalLibrary.h"
#import "../System/LibraryFiles.h"
#import "../RecordedWork.hpp"
#include "TimelineChannel.hpp"
#include "../NativeImage.hpp"
#include "xMetalAir2Nir.hpp"
#include <algorithm>
#include <fstream>
#include <map>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
namespace air=xmetal::air;

@interface xMetalDevice (VCPTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalComputePipelineState (VCPTest)
- (const air::GeneralComputeLayout *)generalTemplate;
@end

namespace {
void checkAIR(const char *path)
{
    std::ifstream input(path,std::ios::binary);
    std::vector<uint8_t> bytes{std::istreambuf_iterator<char>(input),{}};
    std::string reason;
    auto library=air::Library::open(bytes.data(),bytes.size(),reason);
    CHECK(library);
    const auto &entries=library->entries();
    auto entry=std::find_if(entries.begin(),entries.end(),[](const auto &e){return e.name=="VCPRender";});
    CHECK(entry!=entries.end());
    air::Block root;
    CHECK(air::readBitstream(library->archiveData()+entry->offset,entry->size,root,reason));
    air::v2::Options opts;
    opts.generalCompute=true;
    opts.localSize={32,32,1};
    opts.imageblockExtent={32,32};
    opts.imageFormats[2]=air::TextureFormat::R8Unorm;
    opts.imageFormats[3]=air::TextureFormat::RG8Unorm;
    auto compile=[&]{return air::v2::compile(*entry,root,opts,reason);};
    auto shader=compile();
    CHECK(shader && shader->stats().functions==3);
    const auto &bin=shader->binary();
    CHECK(bin.code_bytes && bin.has_barrier && bin.shared_bytes==8192 && bin.uav_count==3 && bin.texture_count==2);
    std::vector<air::Block *> bodies;
    for (auto &module:root.children) if (module.id==8)
        for (auto &body:module.children) if (body.id==12) bodies.push_back(&body);
    CHECK(bodies.size()==3);
    auto &kernel=bodies[0]->records, &warp=bodies[1]->records, &poly=bodies[2]->records;
    CHECK(kernel.size()==93 && warp.size()==183 && poly.size()==29);
    CHECK(kernel[24].code==34 && warp[21].code==34 && warp.back().code==10 && poly.back().code==10);
    auto reject=[&](auto &record,auto change,const char *error) {
        auto saved=record.operands;
        change(record.operands);
        CHECK(!compile() && reason.find(error)!=std::string::npos);
        record.operands=saved;
    };
    reject(kernel[24],[](auto &w){w.at(1)^=16;},"call signature");
    reject(warp[21],[](auto &w){w.pop_back();},"call signature");
    reject(warp.back(),[](auto &w){w.clear();},"Bad AIR return");
    reject(poly.back(),[](auto &w){w.at(0)=6;},"return type");
    // 24A446 exports half2 from the +4 GEP, never from the luma base.
    CHECK(kernel[90].code==34 && kernel[90].operands.at(5)==2);
    reject(kernel[90],[](auto &w){w.at(5)=3;},"export bounds");
    reject(kernel[90],[](auto &w){w.at(8)=90;},"export bounds");
    std::swap(opts.imageFormats[2],opts.imageFormats[3]);
    CHECK(!compile() && reason.find("plane format")!=std::string::npos);
    std::swap(opts.imageFormats[2],opts.imageFormats[3]);
    // Returning the preceding float instead must affect the outer kernel.
    poly.back().operands.at(0)=2;
    auto changed=compile();
    CHECK(changed && (bin.code_bytes!=changed->binary().code_bytes ||
          std::memcmp(bin.code,changed->binary().code,bin.code_bytes)));
}

struct Trace {
    unsigned launches=0;
    uint64_t expected[3]{};
    unsigned side=0;
    std::map<unsigned,uint32_t> regs;
    void inspect(HostChannel &host,uint64_t address,unsigned words,unsigned depth=0) {
        CHECK(depth<3 && words && words<=0xfffff);
        auto *p=reinterpret_cast<const uint32_t *>(host.translate(address,words*4,1));
        for (unsigned i=0;i<words;) {
            auto header=p[i++],type=header>>28,n=header&(type==4 ? 127u : 16383u);
            CHECK((type==4 || type==7) && i+n<=words);
            if (type==4) {
                for (unsigned j=0;j<n;++j) regs[((header>>8)&0x3ffff)+j]=p[i+j];
            } else if (((header>>16)&127)==0x3f) {
                CHECK(n==3);
                inspect(host,p[i]|(uint64_t(p[i+1])<<32),p[i+2],depth+1);
            } else if (((header>>16)&127)==0x33) {
                CHECK(n==4 && p[i+1]==2 && p[i+2]==2 && p[i+3]==1);
                CHECK(regs.at(0xaa00)==3 && regs.at(0xa9d5)==64 && regs.at(0xa9d7)==64);
                uint64_t table=regs.at(0xa9f8)|(uint64_t(regs.at(0xa9f9))<<32);
                auto *d=reinterpret_cast<const uint32_t *>(host.translate(table,3*64,1));
                for (unsigned j=0;j<3;++j)
                    CHECK((d[16*j]|(uint64_t(d[16*j+1]&0x1ffffu)<<32))==expected[j]);
                unsigned uv=(side+1)/2;
                CHECK(d[18]==(side|(side<<15)) && d[34]==(uv|(uv<<15)));
                ++launches;
            }
            i+=n;
        }
    }
};
}

int main(int argc,char **argv)
{
    CHECK(argc==2);
    @autoreleasepool {
        checkAIR(argv[1]);
        Trace trace;
        auto channel=std::make_unique<TimelineChannel>();
        channel->host.device.va_size=128u<<20;
        channel->host.params.max_bo_bytes=32u<<20;
        channel->inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
            trace.regs.clear();
            trace.inspect(host,ib.iova,ib.bytes/4);
        };
        channel->allow(8);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto device=[[xMetalDevice alloc] initWithSession:session];
        NSError *err=nil;
        auto lib=[device newLibraryWithFile:[NSString stringWithUTF8String:argv[1]] error:&err];
        CHECK(lib && !err);
        auto fn=[lib newFunctionWithName:@"VCPRender"];
        auto pso=[device newComputePipelineStateWithFunction:fn error:&err];
        CHECK(pso && !err && pso.generalTemplate);
        const auto &layout=*pso.generalTemplate;
        CHECK(!layout.dualMip && layout.imageblockSampleLength==8 && layout.buffers.size()==1 &&
              layout.buffers[0].minimumBytes==544 && layout.samples.size()==2 && layout.storages.size()==2 &&
              [pso imageblockMemoryLengthForDimensions:MTLSizeMake(32,32,1)]==8192);
        auto queue=[device newCommandQueue];
        auto params=[device newBufferWithLength:544 options:0];
        CHECK(params);
        trace.expected[0]=params.gpuAddress;
        for (bool fp16:{false,true}) {
            trace.side=fp16 ? 61 : 64;
            auto texture=[&](bool chroma,bool write) {
                auto format=chroma ? (fp16 ? MTLPixelFormatRG16Float : MTLPixelFormatRG8Unorm) :
                                     (fp16 ? MTLPixelFormatR16Float : MTLPixelFormatR8Unorm);
                unsigned side=chroma ? (trace.side+1)/2 : trace.side;
                auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:side height:side mipmapped:NO];
                td.storageMode=fp16 ? MTLStorageModePrivate : MTLStorageModeShared;
                td.usage=write ? MTLTextureUsageShaderWrite : MTLTextureUsageShaderRead;
                return [device newTextureWithDescriptor:td];
            };
            auto y=texture(false,false), uv=texture(true,false), outY=texture(false,true), outUV=texture(true,true);
            CHECK(y && uv && outY && outUV);
            auto planeAddress=[&](xMetalTexture *t) -> uint64_t {
                using namespace xmetal::a8xx;
                if (!fp16) return t.backing->gpuAddress();
                ImageSpec spec{colorImageFormat(t.pixelFormat),Placement::PreferCompressed,
                               uint32_t(t.width),uint32_t(t.height),Color|Storage};
                ImageView view{};
                CHECK(bindImage(spec,t.backing->gpuAddress(),t.backing->length(),view));
                return view.storage[0]|(uint64_t(view.storage[1]&0x1ffffu)<<32);
            };
            trace.expected[1]=planeAddress(outY);
            trace.expected[2]=planeAddress(outUV);
            for (unsigned test=0;test<7;++test) @autoreleasepool {
                auto before=trace.launches;
                auto cmd=[queue commandBuffer];
                auto enc=[cmd computeCommandEncoder];
                [enc setComputePipelineState:pso];
                if (test!=1) [enc setImageblockWidth:test==2 ? 16 : 32 height:32];
                [enc setBuffer:params offset:test==3 ? 16 : 0 atIndex:0];
                [enc setTexture:y atIndex:0];
                [enc setTexture:uv atIndex:1];
                [enc setTexture:outY atIndex:2];
                if (test!=4) [enc setTexture:outUV atIndex:3];
                auto size=MTLSizeMake(test==5 ? 16 : 32,32,1);
                if (test==6) [enc dispatchThreads:MTLSizeMake(63,64,1) threadsPerThreadgroup:size];
                else [enc dispatchThreadgroups:MTLSizeMake(2,2,1) threadsPerThreadgroup:size];
                [enc endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                if (!test && cmd.error) NSLog(@"VCPRender %@",cmd.error);
                CHECK((cmd.status==MTLCommandBufferStatusCompleted)==!test &&
                      bool(cmd.submittedFence)==!test && trace.launches==before+!test);
            }
        }
        CHECK(trace.launches==2);
        puts("PASS VCPRender nested AIR calls and returns, 6 malformed modules, 2 PM4 launches, 12 rejected dispatches");
    }
}
