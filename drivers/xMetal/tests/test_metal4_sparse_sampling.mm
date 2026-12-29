// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetal4.h"
#import "../RecordedWork.hpp"
#import "../xMetalLibrary.h"
#import "../xMetalRender.h"
#include "TimelineChannel.hpp"
#include "../System/TextureSlices.hpp"
#include "xMetalAir.hpp"
#include "A840ImageLayout.hpp"
#include "A840Context.hpp"
#include <set>
#include "SparseTableCases.hpp"

using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (SparseSamplingTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

namespace {
constexpr unsigned width=128,height=64;
constexpr uint32_t texel(unsigned x,unsigned y) { return x || y ? 1+x+y*width : 0; }

// Replay only the real copy packets. Inspect the shader's actual descriptor
// addresses at dispatch/draw, without emulating shader execution.
struct Probe {
    unsigned count=0,draws=0,launches=0,copies=0,colorPitch=0,maskPitch=0;
    int mapped=-1;
    bool dense=false,vertex=false;
    unsigned tableSize=0;
    std::vector<uint32_t> feedback;
    bool tableFiltered=false,dualSampler=false,mixed=false;
    struct Plane { NSUInteger offset,pitch,side,cpp; bool resident; uint8_t value=0x4c; };
    std::vector<Plane> shape[2];
    xmetal::a8xx::ImageSpec expected[2];
    uint32_t mipLayers=0;
    bool directional=false;
    unsigned volumePhase=0;
    void inspectVolume(HostChannel &host,uint64_t va,const uint32_t *d,bool mask)
    {
        // Independent offsets for 127x65x9. Color is RGBA16F, feedback is
        // RGBA8. Both are mip-major, but the z strides differ at every mip.
        using namespace xmetal::a8xx;
        ImageSpec spec{mask ? Format::RGBA8Unorm : Format::RGBA16Float,Placement::Linear,127,65,Sampled};
        spec.levels=7;
        const unsigned bytes=mask ? 454656 : 831488,cpp=mask ? 4 : 8;
        ImageView view{};
        CHECK(bindVolumeMips(spec,va,bytes,9,view) && !memcmp(d,view.sampled.data(),64));
        CHECK(!bindVolumeMips(spec,va,bytes-1,9,view));
        CHECK((d[1]>>17)==(9u<<3|3u) && d[2]==(127u|(65u<<15)) && (d[6]>>28)==6);
        CHECK(d[7]==(mask ? 0x03000009u : 0x05000011u));
        auto *data=host.translate(va,bytes,3);
        unsigned offset=0;
        for (unsigned l=0;l<7;++l) {
            const unsigned pitch=(l ? 64 : 128)*cpp;
            const unsigned stride=mask ? (l ? 12288 : 36864) : (l ? 20480 : 69632);
            for (unsigned z=0;z<std::max(1u,9u>>l);++z) {
                for (unsigned y=0;y<(65u>>l);++y) for (unsigned x=0;x<(127u>>l);++x) {
                    int value=-1;
                    if (volumePhase==1 && !l && z==8 && x>=64 && y>=64) value=0x72;
                    if (volumePhase!=3 && l==1 && z==3) value=volumePhase==1 ? 0x35 : 0;
                    if (volumePhase==2 && l==6) value=0xb4;
                    const unsigned expectedByte=mask ? (value<0 ? 255 : 0) : std::max(0,value);
                    for (unsigned k=0;k<cpp;++k) CHECK(data[offset+y*pitch+x*cpp+k]==expectedByte);
                }
                offset+=stride;
            }
        }
        CHECK(offset==bytes);
    }
    std::map<unsigned,uint32_t> regs;
    void inspect(HostChannel &host,uint64_t address,unsigned words,unsigned depth=0)
    {
        CHECK(depth<3 && words && words<=0xfffff);
        auto *p=reinterpret_cast<const uint32_t *>(host.translate(address,words*4,1));
        const unsigned start = (!depth && words >= sm8850gpu::context::prefixWords &&
            std::equal(sm8850gpu::context::prefix.begin(), sm8850gpu::context::prefix.end(), p))
            ? unsigned(sm8850gpu::context::prefixWords) : 0u;
        for (unsigned i=start;i<words;) {
            const auto header=p[i++],type=header>>28,n=header&(type==4 ? 127u : 16383u),op=(header>>16)&127u;
            CHECK((type==4 || type==7) && i+n<=words);
            if (type==4) {
                for (unsigned j=0;j<n;++j) regs[((header>>8)&0x3ffff)+j]=p[i+j];
            } else if (op==0x3f) {
                CHECK(n==3);
                inspect(host,p[i]|(uint64_t(p[i+1])<<32),p[i+2],depth+1);
            } else if (op==0x38 || op==0x33) {
                const bool render=op==0x38;
                const bool bank=tableSize && count>32;
                CHECK(regs.at(render ? vertex ? 0xa822 : 0xa9a7 : 0xa9ba)==(bank ? 0 : count));
                auto reg=render ? vertex ? 0xa8a8 : 0xa9e4 : bank ? 0xa9e8 : 0xa9e6;
                auto at=regs.at(reg)|(uint64_t(regs.at(reg+1))<<32);
                if (bank) {
                    const auto sets=tableFiltered ? 3u : 1u;
                    CHECK(!render && (at&63)==3 && (regs.at(0xa9bb)&3)==sets);
                    CHECK(regs.at(0xa9c0)==sets && regs.at(0xab08)==sets && !regs.count(0xa9e6));
                    at-=3;
                    const auto end=at+64*count;
                    CHECK((regs.at(0xa9f8)|(uint64_t(regs.at(0xa9f9))<<32))==end+64*tableFiltered);
                    if (tableFiltered) {
                        CHECK((regs.at(0xa9ea)|(uint64_t(regs.at(0xa9eb))<<32))==(end|1u));
                        if (dualSampler) {
                            auto s=host.translate(end,32,1);
                            CHECK(std::memcmp(s,s+16,16));
                        }
                    }
                }
                auto *d=reinterpret_cast<const uint32_t *>(host.translate(at,count*64,1));
                std::set<uint64_t> seen;
                const unsigned images=tableSize ? tableSize : count==4 ? 2 : 1;
                const uint32_t *aliases[6]{};
                for (unsigned j=0;j<count;++j,d+=16) {
                    const bool mask=j>=images;
                    const auto va=d[0]|(uint64_t(d[1]&0x1ffffu)<<32);
                    const unsigned ordinal=tableSize && mask ? feedback.at(j-images) : j%images;
                    const unsigned owner=(ordinal+(tableSize && mixed ? 2 : 0))%3;
                    if (tableSize) {
                        auto &prior=aliases[owner+3*mask];
                        if (prior) {
                            // Every alias must duplicate the entire descriptor.
                            // Validate the backing bytes once per distinct view.
                            CHECK(!std::memcmp(prior,d,64));
                            continue;
                        }
                        CHECK(va && seen.insert(va).second);
                        prior=d;
                    } else CHECK(va && seen.insert(va).second);
                    if (volumePhase) {
                        inspectVolume(host,va,d,mask);
                        continue;
                    }
                    if (mipLayers) {
                        using namespace xmetal::a8xx;
                        const auto &spec=expected[mask];
                        ImageLayout l{};
                        ImageView ref{};
                        CHECK(layoutLayeredMips(spec,mipLayers,l) && bindLayeredMips(spec,va,l.bytes,mipLayers,directional,ref));
                        CHECK(!memcmp(d,ref.sampled.data(),64));
                        CHECK(!bindLayeredMips(spec,va,l.bytes-1,mipLayers,directional,ref));
                        CHECK(l.layerBytes==(spec.format==Format::RGBA16Float ? 36864u : 20480u));
                    }
                    if (!shape[mask].empty()) {
                        for (const auto &plane:shape[mask]) {
                            auto data=host.translate(va+plane.offset,plane.pitch*plane.side,3);
                            const auto value=mask ? (plane.resident ? 0 : 255) : (plane.resident ? plane.value : 0);
                            for (NSUInteger y=0;y<plane.side;++y)
                                for (NSUInteger byte=0;byte<plane.side*plane.cpp;++byte)
                                    CHECK(data[y*plane.pitch+byte]==value);
                        }
                        continue;
                    }
                    const auto pitch=mask ? maskPitch : colorPitch;
                    auto data=host.translate(va,pitch*height,3);
                    for (unsigned y=0;y<height;++y) for (unsigned x=0;x<width;++x) {
                        const bool zero=dense || (tableSize && owner==2);
                        bool hole=!zero && (owner || int(x/64)!=mapped);
                        if (mask) CHECK(data[pitch*y+x]==(hole ? 255 : 0));
                        else {
                            const auto actual=reinterpret_cast<const uint32_t *>(data+pitch*y)[x];
                            CHECK(actual==(hole || zero ? 0 : texel(x%64,y)));
                        }
                    }
                }
                if (render) ++draws;
                else ++launches;
            }
            i+=n;
        }
    }
    void retire(HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib)
    {
        auto *words=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
        if (words[0]==0x70758005) {
            host.replay(ib);
            ++copies;
        } else {
            regs.clear();
            inspect(host,ib.iova,ib.bytes/4);
        }
    }
};

void cache(NSString *path)
{
    using namespace xmetal::air;
    auto directory=[NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    CHECK([NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:NO
                                                  attributes:nil error:nil]);
    auto data=[NSData dataWithContentsOfFile:path];
    std::map<std::string,std::vector<uint32_t>> binaries;
    for (bool warm:{false,true}) {
        std::string error;
        auto library=Library::open(static_cast<const uint8_t *>(data.bytes),data.length,error);
        CHECK(library && library->enableGraphicsCache(directory.fileSystemRepresentation,{}));
        unsigned count=0;
        for (const char *name:{"sparseRead","sparseSample","sparseDual","sparseArray","sparseCubeCompute",
                              "sparseCubeArray","sparseMips","sparseVolumeCompute","sparseVolumeRead",
                              "sparseReadChoice","sparseComputeChoice","sparseArrayLod","sparseArrayRead",
                              "sparseCubeLod","sparseCubeRead","sparseCubeArrayLod","sparseCubeArrayRead",
                              "sparseVolumeLod","sparseVolumeFetch",
                              "sparseUint","sparseUshort","sparseUintArray","sparseUintVolume",
                              "sparseVolumeLevels","sparseChoice","sparseArrayLevels","sparseCubeLevels","sparseCubeArrayLevels",
                              "directSparse","selectSparse","sparseCube","sparseVolume",
                              "sparseGather","sparseVertex","fetchSelected"}) {
            const auto stage=!strcmp(name,"sparseVertex") ? Stage::Vertex :
                (count<23 ? Stage::Kernel : Stage::Fragment);
            std::array<TextureFormat,128> formats{};
            auto shader=stage==Stage::Kernel
                ? library->compileGeneralCompute(XMETAL_A840_CHIP_ID,name,{},{128,1,1},64,formats,{},false,error)
                : library->compileGraphics(XMETAL_A840_CHIP_ID,name,stage,{},error);
            if (!shader) std::fprintf(stderr,"%s %s\n",name,error.c_str());
            CHECK(shader);
            if (stage==Stage::Kernel) {
                auto g=shader->generalCompute();
                const unsigned n=!strcmp(name,"sparseDual") || strstr(name,"Choice") ? 2 : 1;
                CHECK(g.samples.size()==2*n);
                for (unsigned i=0;i<n;++i) {
                    auto &mask=g.samples[n+i];
                    CHECK(mask.sparseSource==i && mask.index!=g.samples[i].index && g.validSampleSource(mask));
                    CHECK(!mask.unsignedInteger && g.samples[i].unsignedInteger==(!strncmp(name,"sparseU",7)));
                    mask.unsignedInteger=true;
                    CHECK(!g.validSampleSource(mask));
                    mask.unsignedInteger=false;
                    if (g.samples[i].unsignedInteger) {
                        mask.sampleAccess=g.samples[i].sampleAccess=true;
                        CHECK(!g.validSampleSource(mask));
                        mask.sampleAccess=g.samples[i].sampleAccess=false;
                    }
                    mask.sparseSource=n+i;
                    CHECK(!g.validSampleSource(mask));
                    mask.sparseSource=i;
                }
            } else {
                auto l=shader->interpolated();
                const auto feedback=!strcmp(name,"fetchSelected") ? 0u : !strcmp(name,"sparseChoice") ? 12u : 2u;
                CHECK(l.validLookup() && l.sparseFeedback==feedback);
                l.sparseFeedback|=1u<<l.sampleCount();
                CHECK(!l.validLookup());
            }
            const auto &b=shader->binary();
            CHECK(b.code && b.code_bytes && !(b.code_bytes%4));
            auto &reference=binaries[name];
            if (warm) CHECK(b.code_bytes==reference.size()*4 && !memcmp(reference.data(),b.code,b.code_bytes));
            else reference.assign(b.code,b.code+b.code_bytes/4);
            ++count;
            CHECK(library->graphicsCacheHits()==(warm ? count : 0));
        }
    }
    CHECK([NSFileManager.defaultManager removeItemAtPath:directory error:nil]);
    std::puts("PASS 35 sparse cache reopens, identical code, valid mask sources and rejected malformed slots");
}

// Direct TEX instructions may reserve feedback slots in reverse traversal
// order. A bindless dynamic index instead requires an exact mirrored bank.
static auto tableCache(NSData *data)
{
    using namespace xmetal::air;
    auto directory=[NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    CHECK([NSFileManager.defaultManager createDirectoryAtPath:directory withIntermediateDirectories:NO
                                                  attributes:nil error:nil]);
    std::map<std::string,std::vector<uint32_t>> feedback,code;
    for (bool warm:{false,true}) {
        std::string error;
        auto lib=Library::open(static_cast<const uint8_t *>(data.bytes),data.length,error);
        CHECK(lib && lib->enableGraphicsCache(directory.fileSystemRepresentation,{}));
        unsigned hits=0;
        for (const auto &item:sparseCases) {
            const unsigned n=item.count;
            const bool filter=item.samplers!=0,color=item.colorOnly;
            const std::string name=item.name;
            std::array<TextureFormat,128> formats{};
            auto program=lib->compileGeneralCompute(XMETAL_A840_CHIP_ID,name,{},{n>1024 ? 64u : n>256 ? 1u : n,1,1},64,formats,{},false,error);
            ++hits;
            if (!program) std::fprintf(stderr,"%s: %s\n",name.c_str(),error.c_str());
            CHECK(program && lib->graphicsCacheHits()==(warm ? hits : 0));
            auto g=program->generalCompute();
            CHECK(g.sampleCount()==(color ? n : 2*n) && g.bindlessReads()==(n>16) &&
                  g.samplers.size()==item.samplers && g.validSampleTable(g.samplers.size()));
            CHECK(g.mirroredSamples()==(n>64 && !color));
            if (g.mirroredSamples()) {
                CHECK(g.sampleSourceCount()==n && program->binary().texture_count==std::min(n,128u));
                CHECK(g.sampleAt(g.sampleCount()).slot==UINT32_MAX && g.sampleKey(UINT32_MAX)==UINT32_MAX);
                auto corrupt=g;
                corrupt.samples.back().sparseSource=UINT32_MAX;
                CHECK(!corrupt.validSampleTable(g.samplers.size()));
                corrupt=g;
                corrupt.samples.front().sparseSource=UINT32_MAX;
                CHECK(!corrupt.validSampleTable(g.samplers.size()));
                corrupt=g;
                corrupt.samples.back().slot=0;
                CHECK(!corrupt.validSampleTable(g.samplers.size()));
                corrupt=g;
                corrupt.samples.back().dimension=TextureDimension::Tex1D;
                CHECK(!corrupt.validSampleTable(g.samplers.size()));
                corrupt=g;
                corrupt.sampleRange=UINT32_MAX;
                CHECK(!corrupt.validSampleTable(g.samplers.size()) && !corrupt.sampleCount());
            }
            if (!g.bindlessReads()) {
                auto corrupt=g;
                corrupt.samples.back().sparseSource=GeneralComputeLayout::sparseMirror;
                CHECK(!corrupt.validSampleTable(g.samplers.size()));
            }
            std::set<uint32_t> views;
            std::vector<uint32_t> src;
            for (unsigned i=0;i<n;++i) {
                auto slot=g.sampleAt(i);
                if (item.direct && !i) CHECK(slot.argumentBuffer==UINT32_MAX && slot.index==127);
                else CHECK(slot.argumentBuffer==0 && slot.argumentOffset==8*(i-unsigned(item.direct)));
                CHECK(slot.sampleAccess==filter && slot.sparseSource==UINT32_MAX && slot.slot==i);
                if (color) continue;
                auto mask=g.sampleAt(n+i);
                CHECK(mask.slot==n+i && g.validSampleSource(mask) && mask.sparseSource<n);
                if (g.mirroredSamples()) CHECK(mask.index==std::max(128u,n)+i);
                else CHECK(views.insert(mask.sparseSource).second);
                if (g.bindlessReads()) CHECK(mask.sparseSource==i);
                src.push_back(mask.sparseSource);
                mask.sparseSource=n+i;
                CHECK(!g.validSampleSource(mask));
            }
            if (n>16 && n<=64) {
                std::swap(g.samples[n].sparseSource,g.samples[n+1].sparseSource);
                CHECK(!g.validSampleTable(g.samplers.size()));
            }
            const auto &b=program->binary();
            CHECK(b.code && b.code_bytes && !(b.code_bytes%4));
            std::vector<uint32_t> words(b.code,b.code+b.code_bytes/4);
            if (warm) CHECK(feedback.at(name)==src && code.at(name)==words);
            else { feedback[name]=src; code[name]=words; }
        }
        CHECK(hits==24);
        std::array<TextureFormat,128> formats{};
        auto overflow=lib->compileGeneralCompute(XMETAL_A840_CHIP_ID,"tableRead524289",{},{64,1,1},64,formats,{},false,error);
        CHECK(!overflow && error.find("Too many sparse feedback")!=std::string::npos);
    }
    CHECK([NSFileManager.defaultManager removeItemAtPath:directory error:nil]);
    std::puts("PASS 24 sparse table cache reopens, through 524288 pairs, overflow and corrupt slots");
    return feedback;
}

struct Test {
    Probe probe;
    TimelineChannel *wire;
    id<MTLDevice> device;
    id<MTL4CommandQueue> queue;
    id<MTL4ArgumentTable> table;
    id<MTL4Compiler> compiler;
    id<MTLLibrary> lib;
    id<MTLTexture> src,other,dense;
    id<MTLBuffer> upload,out;
    id<MTLHeap> heap;
    id<MTLSamplerState> sampler;
    explicit Test(NSString *path,unsigned maxBufferBytes=128u<<20) {
        auto channel=std::make_unique<TimelineChannel>();
        wire=channel.get();
        wire->host.allowPrivateBuffers=true;
        wire->host.device.va_size=256u<<20;
        wire->host.params.max_bo_bytes=maxBufferBytes;
        wire->allow(384);
        wire->inspect=[this](HostChannel &h,const NativeAdrenoAbiSubmitBuffer &b) { probe.retire(h,b); };
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        device=(id)[[xMetalDevice alloc] initWithSession:std::move(session)];
        queue=[device newMTL4CommandQueue];
        NSError *error=nil;
        compiler=[device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&error];
        auto bytes=[NSData dataWithContentsOfFile:path];
        CHECK(bytes.length);
        auto data=dispatch_data_create(bytes.bytes,bytes.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        lib=[device newLibraryWithData:data error:&error];
        auto td=[MTL4ArgumentTableDescriptor new];
        td.maxTextureBindCount=128;
        td.maxBufferBindCount=td.maxSamplerStateBindCount=2;
        table=[device newArgumentTableWithDescriptor:td error:&error];
        auto sd=[MTLSamplerDescriptor new];
        sd.minFilter=sd.magFilter=MTLSamplerMinMagFilterLinear;
        sampler=[device newSamplerStateWithDescriptor:sd];
        auto hd=[MTLHeapDescriptor new];
        hd.type=MTLHeapTypePlacement;
        hd.storageMode=MTLStorageModePrivate;
        hd.maxCompatiblePlacementSparsePageSize=MTLSparsePageSize16;
        hd.size=2*16384;
        heap=[device newHeapWithDescriptor:hd];
        auto d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatR8Unorm
            width:width height:height mipmapped:NO];
        d.usage=MTLTextureUsageShaderRead;
        d.storageMode=MTLStorageModeShared;
        probe.maskPitch=[(xMetalTexture *)[device newTextureWithDescriptor:d] bytesPerRow];
        d.pixelFormat=MTLPixelFormatRGBA8Unorm;
        dense=[device newTextureWithDescriptor:d];
        probe.colorPitch=[(xMetalTexture *)dense bytesPerRow];
        d.storageMode=MTLStorageModePrivate;
        d.placementSparsePageSize=MTLSparsePageSize16;
        src=[device newTextureWithDescriptor:d];
        other=[device newTextureWithDescriptor:d];
        upload=[device newBufferWithLength:width*height*4 options:0];
        out=[device newBufferWithLength:width*16 options:0];
        CHECK(compiler && queue && lib && table && sampler && heap && src && other && upload && out && dense &&
              !error && probe.maskPitch>=width && probe.colorPitch>=4*width);
        for (unsigned y=0;y<height;++y) for (unsigned x=0;x<width;++x)
            static_cast<uint32_t *>(upload.contents)[y*width+x]=texel(x,y);
    }
    MTL4LibraryFunctionDescriptor *function(NSString *name) {
        auto d=[MTL4LibraryFunctionDescriptor new];
        d.name=name;
        d.library=lib;
        return d;
    }
    void mapping(int tile) {
        MTL4UpdateSparseTextureMappingOperation op{MTLSparseTextureMappingModeUnmap,MTLRegionMake2D(0,0,2,1),0,0,0};
        [queue updateTextureMappings:src heap:nil operations:&op count:1];
        if (tile>=0) {
            op.mode=MTLSparseTextureMappingModeMap;
            op.textureRegion=MTLRegionMake2D(tile,0,1,1);
            [queue updateTextureMappings:src heap:heap operations:&op count:1];
        }
        probe.mapped=tile;
    }
    template<class F> void submit(NSArray *resources,F record,bool ok,bool remap=false) {
        auto gate=remap ? [device newSharedEvent] : nil;
        if (gate) [queue waitForEvent:gate value:1];
        auto set=[device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nil];
        for (id r in resources) [set addAllocation:r];
        [set commit];
        auto allocator=[device newCommandAllocator];
        auto cmd=[device newCommandBuffer];
        [cmd beginCommandBufferWithAllocator:allocator];
        [cmd useResidencySet:set];
        record(cmd);
        [cmd endCommandBuffer];
        auto done=dispatch_semaphore_create(0);
        auto opts=[MTL4CommitOptions new];
        __block NSError *error=nil;
        [opts addFeedbackHandler:^(id<MTL4CommitFeedback> fb) {
            error=fb.error;
            dispatch_semaphore_signal(done);
        }];
        __unsafe_unretained id<MTL4CommandBuffer> commands[]={cmd};
        const auto before=wire->snapshot().submissions;
        [queue commit:commands count:1 options:opts];
        if (gate) {
            // A different queue maps the physical page after recording.
            // The waiting consumer must use the new page for both views.
            auto producer=[device newMTL4CommandQueue];
            std::swap(producer,queue);
            mapping(1);
            std::swap(producer,queue);
            [producer signalEvent:gate value:1];
        }
        CHECK(!dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)));
        if (bool(error)==ok) NSLog(@"Unexpected result %@",error);
        const auto after=wire->snapshot().submissions;
        if ((after>before)!=ok) std::fprintf(stderr,"before=%u after=%u ok=%u launches=%u draws=%u copies=%u\n",before,after,ok,probe.launches,probe.draws,probe.copies);
        CHECK(!error==ok && (after>before)==ok);
        [allocator reset];
    }
    enum Mode { Normal, Dense, Remap, MissingHeap, MissingImage, WrongKind, BadFilter, Write, WrongScalar };
    void compute(NSString *name,unsigned count,Mode mode=Normal,id<MTLBuffer> producer=nil) {
        const bool two=count==4,filtered=[name isEqual:@"sparseSample"] || [name isEqual:@"sparseComputeChoice"] ||
            probe.volumePhase || !probe.shape[0].empty();
        const bool valid=mode<=Remap;
        probe.count=count;
        probe.dense=mode==Dense;
        auto d=[MTL4ComputePipelineDescriptor new];
        d.computeFunctionDescriptor=function(name);
        NSError *error=nil;
        auto pipeline=[compiler newComputePipelineStateWithDescriptor:d compilerTaskOptions:nil error:&error];
        if (error) NSLog(@"%@ %@",name,error);
        CHECK(pipeline && !error);
        NSMutableArray *resources=[@[src,other,heap,upload,out,dense] mutableCopy];
        if (producer) [resources addObject:producer];
        if (mode==MissingHeap) [resources removeObject:heap];
        if (mode==MissingImage) [resources removeObject:src];
        __attribute__((objc_precise_lifetime)) id<MTLSamplerState> state=sampler;
        if (mode==BadFilter) {
            auto desc=[MTLSamplerDescriptor new];
            desc.minFilter=desc.magFilter=MTLSamplerMinMagFilterLinear;
            desc.reductionMode=MTLSamplerReductionModeMinimum;
            state=[device newSamplerStateWithDescriptor:desc];
            CHECK(state);
        }
        const auto before=probe.launches;
        submit(resources,[&](id<MTL4CommandBuffer> cmd) {
            auto e=[cmd computeCommandEncoder];
            if (producer) {
                [e fillBuffer:producer range:NSMakeRange(0,16384) value:probe.volumePhase==1 ? 0x72 : 0xb4];
                [e fillBuffer:producer range:NSMakeRange(16384,16384) value:probe.volumePhase==1 ? 0x35 : 0];
                [e barrierAfterEncoderStages:MTLStageBlit beforeEncoderStages:MTLStageDispatch
                        visibilityOptions:MTL4VisibilityOptionDevice];
            } else if (!before) {
                [e copyFromBuffer:upload sourceOffset:0 sourceBytesPerRow:4*width sourceBytesPerImage:upload.length
                    sourceSize:MTLSizeMake(width,height,1) toTexture:src destinationSlice:0 destinationLevel:0
                    destinationOrigin:MTLOriginMake(0,0,0)];
                [e barrierAfterEncoderStages:MTLStageBlit beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
            }
            [e setComputePipelineState:pipeline];
            [table setAddress:out.gpuAddress atIndex:1];
            [table setTexture:(mode==WrongKind ? sampler.gpuResourceID : (probe.dense ? dense : src).gpuResourceID) atIndex:3];
            if (two) [table setTexture:other.gpuResourceID atIndex:4];
            if (filtered) [table setSamplerState:state.gpuResourceID atIndex:1];
            [e setArgumentTable:table];
            const auto threads=std::min<NSUInteger>(src.width,width);
            [e dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(threads,1,1)];
            [table setTexture:{} atIndex:3];
            [table setTexture:{} atIndex:4];
            [table setAddress:0 atIndex:1];
            [table setSamplerState:{} atIndex:1];
            [e endEncoding];
        },valid,mode==Remap);
        CHECK(probe.launches==before+valid);
        const char *why[]={"mapped/holes","fully backed","late cross-queue remap","missing heap",
                           "missing texture","non-texture ID","minimum reduction","shader write","wrong scalar type"};
        if (valid) std::printf("PASS %s %s, descriptors %u\n",name.UTF8String,why[mode],count);
        else std::printf("PASS rejected %s %s before submission\n",name.UTF8String,why[mode]);
    }
    void argumentTables(NSString *path,bool small=false) {
        NSError *error=nil;
        auto data=[NSData dataWithContentsOfFile:path];
        auto slots=small ? decltype(tableCache(data)){} : tableCache(data);
        auto bytes=dispatch_data_create(data.bytes,data.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        auto library=[device newLibraryWithData:bytes error:&error];
        CHECK(library && !error);
        auto sd=[MTLSamplerDescriptor new];
        sd.supportArgumentBuffers=YES;
        auto nearest=[device newSamplerStateWithDescriptor:sd];
        sd.minFilter=sd.magFilter=MTLSamplerMinMagFilterLinear;
        auto linear=[device newSamplerStateWithDescriptor:sd];
        CHECK(nearest && linear);
        enum Failure { Valid, NoHeap, NoSource, NoTable, Truncated, WrongKind, Stale, InsufficientBO, WrongSampler, MissingDirect };
        auto run=[&](NSString *name,unsigned n,bool filtered,Failure failure,bool remap=false) {
            auto desc=[MTL4ComputePipelineDescriptor new];
            auto entry=function(name);
            entry.library=library;
            desc.computeFunctionDescriptor=entry;
            NSError *err=nil;
            auto pipeline=[compiler newComputePipelineStateWithDescriptor:desc compilerTaskOptions:nil error:&err];
            CHECK(pipeline && !err);
            const bool dual=[name hasPrefix:@"tableDual"];
            const bool mixed=[name isEqual:@"tableMixed66"];
            const auto count=n-unsigned(mixed);
            const auto length=sizeof(MTLResourceID)*(count+2*dual-(failure==Truncated));
            auto root=[device newBufferWithLength:length options:MTLResourceStorageModeShared];
            auto output=[device newBufferWithLength:16*n options:MTLResourceStorageModeShared];
            auto ids=static_cast<MTLResourceID *>(root.contents);
            CHECK(root && output && ids);
            std::memset(ids,0,length);
            NSMutableArray *resources=[@[src,other,dense,heap,root,output] mutableCopy];
            if (failure==NoHeap) [resources removeObject:heap];
            if (failure==NoSource) [resources removeObject:src];
            if (failure==NoTable) [resources removeObject:root];
            probe.dense=false;
            probe.tableSize=n;
            if (!small) probe.feedback=slots.at(name.UTF8String);
            probe.tableFiltered=filtered;
            probe.dualSampler=dual;
            probe.mixed=mixed;
            probe.count=!small && probe.feedback.empty() ? n : n*2;
            const auto before=probe.launches;
            submit(resources,[&](id<MTL4CommandBuffer> cmd) {
                auto e=[cmd computeCommandEncoder];
                [e setComputePipelineState:pipeline];
                [table setAddress:root.gpuAddress atIndex:0];
                [table setAddress:output.gpuAddress atIndex:1];
                if (mixed && failure!=MissingDirect) [table setTexture:dense.gpuResourceID atIndex:127];
                if (filtered && !dual) [table setSamplerState:sampler.gpuResourceID atIndex:1];
                [e setArgumentTable:table];
                const unsigned width=n>1024 ? 64u : n>256 ? 1u : n;
                [e dispatchThreadgroups:MTLSizeMake(n/width,1,1) threadsPerThreadgroup:MTLSizeMake(width,1,1)];
                [e endEncoding];
                [table setAddress:0 atIndex:0];
                [table setAddress:0 atIndex:1];
                [table setSamplerState:{} atIndex:1];
                if (mixed) [table setTexture:{} atIndex:127];
                // Populate after encoding. Repeated IDs share one snapshot.
                for (unsigned i=0;i<length/sizeof(*ids);++i)
                    ids[i]=(i%3==2 ? dense : i%3 ? other : src).gpuResourceID;
                if (dual) {
                    ids[n]=nearest.gpuResourceID;
                    if (failure!=Truncated) ids[n+1]=failure==WrongSampler ? src.gpuResourceID : linear.gpuResourceID;
                }
                if (failure==WrongKind) ids[count-1]=sampler.gpuResourceID;
                if (failure==Stale) ids[count-1]._impl=UINT64_MAX;
            },failure==Valid,remap);
            CHECK(probe.launches==before+(failure==Valid));
            probe.tableSize=0;
            std::printf("PASS %s %s, %u descriptors, case %u\n",
                        name.UTF8String,failure==Valid ? "dispatch" : "rejected",probe.count,unsigned(failure));
        };
        if (small) {
            CHECK(device.maxBufferLength==64u<<20);
            // The two texture banks alone fit exactly, but the UAVs do not.
            run(@"tableRead524288",524288,false,InsufficientBO);
            return;
        }
        for (const auto &item:sparseCases) run(@(item.name),item.count,item.samplers!=0,Valid);
        for (unsigned n:{33u,129u}) for (auto bad:{WrongSampler,Truncated})
            run([NSString stringWithFormat:@"tableDual%u",n],n,true,bad);
        run(@"tableMixed66",66,false,MissingDirect);
        for (auto bad:{NoHeap,NoSource,NoTable,Truncated,WrongKind,Stale}) {
            run(@"tableRead4",4,false,bad);
            run(@"tableSample64",64,true,bad);
            run(@"tableColor129",129,false,bad);
            run(@"tableRead65",65,false,bad);
            run(@"tableSample257",257,true,bad);
        }
        run(@"tableSample33",33,true,Valid,true);
        mapping(0);
    }
    void volumeMips() {
        auto d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA16Float
            width:127 height:65 mipmapped:NO];
        d.textureType=MTLTextureType3D;
        d.depth=9;
        d.mipmapLevelCount=7;
        d.usage=MTLTextureUsageShaderRead;
        d.storageMode=MTLStorageModePrivate;
        d.placementSparsePageSize=MTLSparsePageSize16;
        src=[device newTextureWithDescriptor:d];
        auto alias=[device newBufferWithLength:32768 options:MTLResourceStorageModePrivate
                       placementSparsePageSize:MTLSparsePageSize16];
        CHECK(src && alias && src.depth==9 && src.firstMipmapInTail==7 && !src.tailSizeInBytes);
        auto original=sampler;
        auto sd=[MTLSamplerDescriptor new];
        sd.minFilter=sd.magFilter=MTLSamplerMinMagFilterLinear;
        sd.mipFilter=MTLSamplerMipFilterLinear;
        sampler=[device newSamplerStateWithDescriptor:sd];
        CHECK(sampler);
        MTL4UpdateSparseBufferMappingOperation buffer{MTLSparseTextureMappingModeMap,{0,2},0};
        [queue updateBufferMappings:alias heap:heap operations:&buffer count:1];
        MTL4UpdateSparseTextureMappingOperation ops[]{
            {MTLSparseTextureMappingModeMap,MTLRegionMake3D(1,2,8,1,1,1),0,0,0},
            {MTLSparseTextureMappingModeMap,MTLRegionMake3D(0,0,3,1,1,1),1,0,1}};
        [queue updateTextureMappings:src heap:heap operations:ops count:2];
        probe.volumePhase=1;
        compute(@"sparseVolumeLod",2,Normal,alias);
        render(@"sparseVolumeLevels",2);
        // Alias the final partial tile to the last mip, then unmap only
        // the old address. A GPU write of zero is still a resident page.
        MTL4CopySparseTextureMappingOperation copy{ops[0].textureRegion,0,0,MTLOriginMake(0,0,0),6,0};
        [queue copyTextureMappingsFromTexture:src toTexture:src operations:&copy count:1];
        ops[0].mode=MTLSparseTextureMappingModeUnmap;
        [queue updateTextureMappings:src heap:nil operations:ops count:1];
        probe.volumePhase=2;
        compute(@"sparseVolumeFetch",2,Normal,alias);
        compute(@"sparseVolumeLod",2);
        ops[0].textureRegion=MTLRegionMake3D(0,0,0,1,1,1);
        ops[0].textureLevel=6;
        ops[1].mode=MTLSparseTextureMappingModeUnmap;
        [queue updateTextureMappings:src heap:nil operations:ops count:2];
        probe.volumePhase=3;
        compute(@"sparseVolumeFetch",2);
        probe.volumePhase=0;
        sampler=original;
        std::puts("PASS sparse 3D 127x65x9, 7 mips, 19 z planes, RGBA16F/8 snapshots, alias GPU writes, edge tile, resident zero and unmap");
    }
    void shaped(NSString *name,MTLTextureType type,MTLPixelFormat format,NSUInteger levels=1) {
        const bool cube=cubeTextureType(type),array=type==MTLTextureTypeCubeArray || type==MTLTextureType2DArray;
        const bool volume=type==MTLTextureType3D;
        const NSUInteger side=32,arrays=array ? 2 : 1,slices=volume ? 3 : textureSlices(type,arrays);
        const bool integer=format==MTLPixelFormatRG16Uint || format==MTLPixelFormatRG32Uint;
        const NSUInteger cpp=format==MTLPixelFormatRGBA32Float ? 16 :
            format==MTLPixelFormatRGBA16Float || format==MTLPixelFormatRGBA16Unorm ||
            format==MTLPixelFormatRG32Float || format==MTLPixelFormatRG32Uint ? 8 : 4;
        auto d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:side height:side mipmapped:NO];
        d.usage=MTLTextureUsageShaderRead;
        d.textureType=type;
        d.arrayLength=arrays;
        d.depth=volume ? slices : 1;
        d.mipmapLevelCount=levels;
        d.storageMode=MTLStorageModePrivate;
        d.placementSparsePageSize=MTLSparsePageSize16;
        auto image=[device newTextureWithDescriptor:d];
        CHECK(image && image.textureType==type && image.mipmapLevelCount==levels &&
              image.depth==d.depth && image.arrayLength==arrays && image.firstMipmapInTail==levels && !image.tailSizeInBytes);
        const auto layer=slices-1,level=levels>1 ? levels-2 : 0;
        MTL4UpdateSparseTextureMappingOperation map{MTLSparseTextureMappingModeMap,MTLRegionMake2D(0,0,1,1),0,0,0};
        map.textureSlice=volume ? 0 : layer;
        map.textureRegion.origin.z=volume ? layer : 0;
        map.textureLevel=level;
        [queue updateTextureMappings:image heap:heap operations:&map count:1];
        memset(upload.contents,0x4c,upload.length);
        submit(@[image,heap,upload],[&](id<MTL4CommandBuffer> cmd) {
            auto e=[cmd computeCommandEncoder];
            auto size=side>>level;
            [e copyFromBuffer:upload sourceOffset:0 sourceBytesPerRow:cpp*size sourceBytesPerImage:cpp*size*size
                 sourceSize:MTLSizeMake(size,size,1) toTexture:image destinationSlice:map.textureSlice destinationLevel:level
                 destinationOrigin:map.textureRegion.origin];
            [e endEncoding];
        },true);
        // A late mapping copy aliases the selected page into a separate image.
        src=[device newTextureWithDescriptor:d];
        MTL4CopySparseTextureMappingOperation copy{MTLRegionMake2D(0,0,1,1),0,0,MTLOriginMake(0,0,0),0,0};
        copy.sourceLevel=copy.destinationLevel=level;
        copy.sourceSlice=copy.destinationSlice=map.textureSlice;
        copy.sourceRegion.origin=copy.destinationOrigin=map.textureRegion.origin;
        [queue copyTextureMappingsFromTexture:image toTexture:src operations:&copy count:1];
        map.mode=MTLSparseTextureMappingModeUnmap;
        [queue updateTextureMappings:image heap:nil operations:&map count:1];
        d.placementSparsePageSize=MTLSparsePageSize(0);
        d.storageMode=MTLStorageModeShared;
        const bool layered=(cube || array) && levels>1;
        if (layered) {
            // Keep both end faces live at distinct LODs with distinct data.
            // The last face is aliased, the base face uses a second heap page.
            MTL4UpdateSparseTextureMappingOperation base{MTLSparseTextureMappingModeMap,MTLRegionMake2D(0,0,1,1),0,0,1};
            [queue updateTextureMappings:src heap:heap operations:&base count:1];
            memset(upload.contents,0x93,upload.length);
            submit(@[src,heap,upload],[&](id<MTL4CommandBuffer> cmd) {
                auto e=[cmd computeCommandEncoder];
                [e copyFromBuffer:upload sourceOffset:0 sourceBytesPerRow:cpp*side sourceBytesPerImage:cpp*side*side
                       sourceSize:MTLSizeMake(side,side,1) toTexture:src destinationSlice:0 destinationLevel:0
                destinationOrigin:MTLOriginMake(0,0,0)];
                [e endEncoding];
            },true);
        }
        probe.mipLayers=layered ? uint32_t(slices) : 0;
        for (unsigned mask:{0u,1u}) {
            if (mask) d.pixelFormat=cube || levels>1 ? MTLPixelFormatRGBA8Unorm : MTLPixelFormatR8Unorm;
            const NSUInteger bytes=mask ? (cube || levels>1 ? 4 : 1) : cpp;
            auto &shape=probe.shape[mask];
            shape.clear();
            if (layered) {
                using namespace xmetal::a8xx;
                auto f=d.pixelFormat==MTLPixelFormatRGBA16Float ? Format::RGBA16Float :
                       d.pixelFormat==MTLPixelFormatRGBA8Unorm_sRGB ? Format::RGBA8Unorm_sRGB : Format::RGBA8Unorm;
                ImageSpec spec{f,Placement::Linear,uint32_t(side),uint32_t(side),Sampled};
                spec.levels=uint32_t(levels);
                probe.expected[mask]=spec;
                // These 32x32 images have a fixed 64-texel row pitch.
                // Calculate offsets independently from the sparse code.
                NSUInteger row=bytes*64,at=0,stride=bytes==8 ? 36864 : 20480;
                for (NSUInteger l=0;l<levels;++l) {
                    for (NSUInteger i=0;i<slices;++i) {
                        const bool base=!l && !i;
                        shape.push_back({at+i*stride,row,side>>l,bytes,base || (l==level && i==layer),
                                         uint8_t(base ? 0x93 : 0x4c)});
                    }
                    at+=row*(side>>l);
                }
                continue;
            }
            auto ref=(xMetalTexture *)[device newTextureWithDescriptor:d];
            CHECK(ref);
            for (NSUInteger l=0;l<levels;++l) for (NSUInteger i=0;i<slices;++i) {
                NSUInteger offset=0,pitch=0;
                CHECK([ref mip:l offset:&offset pitch:&pitch]);
                offset+=i*LinearSliceLayout::measure(pitch,side).stride;
                shape.push_back({offset,pitch,side>>l,bytes,l==level && i==layer});
            }
        }
        if (layered) {
            auto original=sampler;
            auto sd=[MTLSamplerDescriptor new];
            sd.minFilter=sd.magFilter=MTLSamplerMinMagFilterLinear;
            sd.mipFilter=MTLSamplerMipFilterLinear;
            sampler=[device newSamplerStateWithDescriptor:sd];
            CHECK(sampler);
            probe.directional=cube;
            compute(name,2);
            render(cube ? (array ? @"sparseCubeArrayLevels" : @"sparseCubeLevels") : @"sparseArrayLevels",2);
            probe.directional=false;
            compute(cube ? (array ? @"sparseCubeArrayRead" : @"sparseCubeRead") : @"sparseArrayRead",2);
            sampler=original;
        } else compute(name,2);
        if (type==MTLTextureTypeCube && !layered) render(@"sparseCube",2);
        if (integer) {
            compute(name,2,MissingHeap);
            compute(name,2,MissingImage);
            compute(volume ? @"sparseVolumeRead" : array ? @"sparseArrayRead" : @"sparseRead",2,WrongScalar);
            d.storageMode=MTLStorageModePrivate;
            d.placementSparsePageSize=MTLSparsePageSize16;
            d.pixelFormat=format;
            d.mipmapLevelCount=2;
            CHECK(![device newTextureWithDescriptor:d]);
            d.mipmapLevelCount=1;
            d.usage=MTLTextureUsageShaderWrite;
            CHECK(![device newTextureWithDescriptor:d]);
        } else if (volume) {
            compute(@"sparseVolumeRead",2);
            render(@"sparseVolume",2);
        }
        std::printf("PASS sparse type=%lu format=%lu levels=%lu slices=%lu late mapping copy and source unmap\n",
                    (unsigned long)type,(unsigned long)format,levels,slices);
    }
    void render(NSString *name,unsigned count) {
        probe.count=count;
        probe.dense=false;
        auto d=[MTL4RenderPipelineDescriptor new];
        probe.vertex=[name isEqual:@"sparseVertex"];
        d.vertexFunctionDescriptor=function(probe.vertex ? name : @"sparseTriangle");
        d.fragmentFunctionDescriptor=function(probe.vertex ? @"sparseFlat" : name);
        d.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
        NSError *error=nil;
        auto pipeline=[compiler newRenderPipelineStateWithDescriptor:d compilerTaskOptions:nil error:&error];
        if (error) NSLog(@"%@ %@",name,error);
        CHECK(pipeline && !error);
        auto tex=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
            width:64 height:64 mipmapped:NO];
        tex.usage=MTLTextureUsageRenderTarget;
        tex.storageMode=MTLStorageModeShared;
        auto target=[device newTextureWithDescriptor:tex];
        auto pass=[MTL4RenderPassDescriptor new];
        pass.colorAttachments[0].texture=target;
        pass.colorAttachments[0].loadAction=MTLLoadActionLoad;
        pass.colorAttachments[0].storeAction=MTLStoreActionStore;
        const auto before=probe.draws;
        auto clip=[device newBufferWithLength:16 options:0];
        std::fill_n(static_cast<float *>(clip.contents),4,1.0f);
        submit(@[src,other,heap,target,clip],[&](id<MTL4CommandBuffer> cmd) {
            auto r=[cmd renderCommandEncoderWithDescriptor:pass];
            [r setRenderPipelineState:pipeline];
            if (!probe.vertex) {
                auto vd=[MTL4ArgumentTableDescriptor new];
                vd.maxBufferBindCount=1;
                auto constants=[device newArgumentTableWithDescriptor:vd error:nil];
                [constants setAddress:clip.gpuAddress atIndex:0];
                [r setArgumentTable:constants atStages:MTLRenderStageVertex];
                [table setSamplerState:sampler.gpuResourceID atIndex:0];
            }
            [table setTexture:src.gpuResourceID atIndex:0];
            if (count==4) [table setTexture:other.gpuResourceID atIndex:1];
            [r setArgumentTable:table atStages:probe.vertex ? MTLRenderStageVertex : MTLRenderStageFragment];
            [r drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
            [table setAddress:0 atIndex:0];
            [table setTexture:{} atIndex:0];
            if (count==4) [table setTexture:{} atIndex:1];
            [table setSamplerState:{} atIndex:0];
            [r endEncoding];
        },true);
        CHECK(probe.draws>before);
        std::printf("PASS %s draw, descriptors %u\n",name.UTF8String,count);
    }
};
}
int main(int argc,char **argv)
{
    std::setbuf(stdout,nullptr);
    CHECK(argc==3);
    Events final;
    @autoreleasepool {
        auto path=[NSString stringWithUTF8String:argv[1]];
        cache(path);
        Test t(path);
        t.mapping(0);
        t.compute(@"sparseRead",2);
        t.compute(@"sparseSample",2);
        t.compute(@"sparseColorOnly",1);
        t.compute(@"sparseCheckOnly",2);
        t.compute(@"sparseDual",4);
        t.argumentTables(@(argv[2]));
        @autoreleasepool {
            Test limited(path,64u<<20);
            limited.mapping(0);
            limited.argumentTables(@(argv[2]),true);
        }
        t.compute(@"sparseReadChoice",4);
        t.compute(@"sparseComputeChoice",4);
        for (auto mode:{Test::Dense,Test::MissingHeap,Test::MissingImage,Test::WrongKind})
            t.compute(@"sparseRead",2,mode);
        t.compute(@"sparseUint",2,Test::WrongScalar);
        t.compute(@"sparseSample",2,Test::BadFilter);
        t.compute(@"writeDense",0,Test::Write);
        t.mapping(-1);
        t.compute(@"sparseRead",2);
        t.compute(@"sparseSample",2,Test::Remap);
        t.render(@"directSparse",2);
        t.render(@"sparseChoice",4);
        t.render(@"selectSparse",2);
        t.render(@"fetchSelected",1);
        t.render(@"sparseGather",2);
        t.render(@"sparseVertex",2);
        t.volumeMips();
        t.shaped(@"sparseArrayLod",MTLTextureType2DArray,MTLPixelFormatRGBA16Float,6);
        t.shaped(@"sparseCubeLod",MTLTextureTypeCube,MTLPixelFormatRGBA8Unorm,6);
        t.shaped(@"sparseCubeArrayLod",MTLTextureTypeCubeArray,MTLPixelFormatRGBA8Unorm_sRGB,6);
        t.shaped(@"sparseVolumeCompute",MTLTextureType3D,MTLPixelFormatRGBA8Unorm);
        t.shaped(@"sparseArray",MTLTextureType2DArray,MTLPixelFormatRGBA16Float);
        t.shaped(@"sparseCubeCompute",MTLTextureTypeCube,MTLPixelFormatBGRA8Unorm);
        t.shaped(@"sparseCubeArray",MTLTextureTypeCubeArray,MTLPixelFormatRGBA8Unorm_sRGB);
        for (auto format:{MTLPixelFormatRGBA8Unorm,MTLPixelFormatBGRA8Unorm_sRGB,MTLPixelFormatRGBA16Float,
                          MTLPixelFormatRG16Unorm,MTLPixelFormatRGBA16Unorm})
            t.shaped(@"sparseMips",MTLTextureType2D,format,6);
        for (auto format:{MTLPixelFormatR32Float,MTLPixelFormatRG16Float,MTLPixelFormatRG32Float,MTLPixelFormatRGBA32Float})
            t.shaped(@"sparseSample",MTLTextureType2D,format);
        t.shaped(@"sparseUint",MTLTextureType2D,MTLPixelFormatRG32Uint);
        t.shaped(@"sparseUshort",MTLTextureType2D,MTLPixelFormatRG16Uint);
        t.shaped(@"sparseUintArray",MTLTextureType2DArray,MTLPixelFormatRG16Uint);
        t.shaped(@"sparseUintVolume",MTLTextureType3D,MTLPixelFormatRG32Uint);
        CHECK(t.probe.copies && t.probe.draws && t.probe.launches);
        final=t.wire->snapshot();
    }
    CHECK(final.waitForClose());
}
