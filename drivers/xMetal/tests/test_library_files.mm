// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../System/LibraryFiles.h"
#include "../System/LibraryTrace.hpp"
#import "../System/RuntimeStitch.h"
#include <CommonCrypto/CommonDigest.h>
#import "../RecordedWork.hpp"
#include "TimelineChannel.hpp"
#include "IB2Oracle.hpp"
#include "A840GeneralCompute.hpp"
#include <map>
#import "../System/LibraryStorage.hpp"
#include <sys/stat.h>
#include <chrono>
#include <iostream>
#include <set>

using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalLibrary (Testing)
- (const xmetal::air::Library *)catalog;
@end
@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

static void verifyStitchInputs(xMetalDevice *device, xMetalLibrary *library)
{
    auto fn = [library newFunctionWithName:@"increment"];
    CHECK(fn);
    NSArray *functions = @[fn];
    NSString *dag = @"DAGS {\ncomposed {\nOUTPUT(node_output) : FUNCTION(increment), INPUT(0);\n}\n}\n";
    auto rejects = [&](NSString *text, NSArray *items, MTLLibraryError expected) {
        NSError *why = nil;
        CHECK(![device newLibraryWithDAG:text functions:items error:&why]);
        CHECK([why.domain isEqual:MTLLibraryErrorDomain] && why.code == NSInteger(expected));
    };
    rejects(dag, @[], MTLLibraryErrorUnsupported);
    rejects(dag, @[[NSObject new]], MTLLibraryErrorUnsupported);
    rejects(@"", functions, MTLLibraryErrorCompileFailure);
    rejects(@"bad\0dag", functions, MTLLibraryErrorCompileFailure);
    CHECK(![device newLibraryWithDAG:@"" functions:functions error:nullptr]);
    auto desc = [MTLStitchedLibraryDescriptor new];
    NSError *error = nil;
    CHECK(![device newLibraryWithStitchedDescriptorSPI:desc error:&error]);
    CHECK([error.domain isEqual:MTLLibraryErrorDomain] && error.code == MTLLibraryErrorUnsupported);
    std::puts("PASS direct DAG input validation and stitched descriptor SPI errors");
}

static int verifyArchives(xMetalDevice *device, NSURL *root)
{
    struct Sample { const char *path; size_t modules, names; };
    constexpr auto celosiaPath="ExtensionKit/Extensions/MercuryPosterExtension.appex/Celosia.metallib";
    const Sample samples[]={
        {"CoreImage/PortraitFilters.cifilter/portrait_filters_archive_bin.metallib",142,133},
        {"CoreImage/PortraitFilters.cifilter/portrait_filters_fullsize_archive_bin.metallib",178,157},
        {"Frameworks/CoreImage.framework/coreui_archive_bin.metallib",16,16},
        {"Frameworks/CoreImage.framework/photo_style_archive_bin.metallib",11,11},
        {"Frameworks/CoreImage.framework/redeye_repair_archive_bin.metallib",26,25},
        {"PrivateFrameworks/CMCapture.framework/BWPreviewStitcherNodeCoreImageArchive_bin.metallib",84,79},
        {"PrivateFrameworks/CMCapture.framework/BWVideoPIPOverlayNodeCoreImageArchive_bin.metallib",12,9},
        {"PrivateFrameworks/CameraUI.framework/FRSVCoreImageArchive_bin.metallib",60,57},
        {"VideoProcessors/CCPortrait.bundle/ccportrait_archive_bin.metallib",352,162},
        {"PrivateFrameworks/AgentCanvasUICore.framework/binary.metallib",2,2},
        {"PrivateFrameworks/IconRendering.framework/binary.metallib",7,7},
        {"PrivateFrameworks/RenderBox.framework/archive.metallib",33,23},
        {celosiaPath,4,2}
    };
    for (const auto &sample:samples) @autoreleasepool {
        auto descriptor=[MTLBinaryArchiveDescriptor new];
        descriptor.url=[root URLByAppendingPathComponent:@(sample.path)];
        auto names=xMetalArchiveEntries(descriptor.url);
        CHECK(names.count==sample.modules && [NSSet setWithArray:names].count==sample.names);
        NSError *error=nil;
        auto archive=[(id<MTLDevice>)device newBinaryArchiveWithDescriptor:descriptor error:&error];
        CHECK(archive && !error && archive.device==(id)device);
    }
    auto data=[NSMutableData dataWithContentsOfURL:[root URLByAppendingPathComponent:@(samples[2].path)]];
    CHECK(data.length>4096);
    auto bytes=static_cast<uint8_t *>(data.mutableBytes);
    auto word=[&](size_t off) {
        uint64_t value;
        CHECK(off<=data.length-sizeof(value));
        std::memcpy(&value,bytes+off,sizeof(value));
        return value;
    };
    auto url=[NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString]];
    auto reject=[&](size_t off) {
        CHECK(off<data.length);
        bytes[off]^=1;
        CHECK([data writeToURL:url atomically:YES]);
        CHECK(!xMetalArchiveEntries(url));
        bytes[off]^=1;
    };
    const auto note=word(32+72+24);
    const auto libraries=word(note), modules=word(note+16), objects=word(note+48), pipelines=word(note+80);
    reject(libraries);
    reject(libraries+16);
    reject(modules+32);
    reject(objects+8);
    reject(pipelines);
    for (NSString *tag in @[@"STCI",@"AIRS"]) {
        auto range=[data rangeOfData:[tag dataUsingEncoding:NSASCIIStringEncoding] options:0 range:NSMakeRange(0,data.length)];
        CHECK(range.location!=NSNotFound);
        reject(range.location+([tag isEqualToString:@"STCI"] ? 11 : 0));
    }
    auto celosia=[root URLByAppendingPathComponent:@(celosiaPath)];
    NSString *alias=@"__celosia::fragmentShader_1";
    NSArray *expected=@[alias,alias,alias,@"celosia::vertexShader"];
    CHECK([xMetalArchiveEntries(celosia) isEqual:expected]);
    data=[NSMutableData dataWithContentsOfURL:celosia];
    CHECK(data.length>4096);
    bytes=static_cast<uint8_t *>(data.mutableBytes);
    const auto directory=word(32+72+24),libs=word(directory),mods=word(directory+16);
    const auto base=word(libs+16),variant=word(libs+40+16);
    const auto binding=word(directory+48),pairs=word(directory+64),render=word(directory+80);
    reject(libs);
    reject(mods+32);
    reject(base+word(base+72)+24);
    const auto air=variant+word(variant+72);
    reject(air+24);
    auto sizeTag=[data rangeOfData:[@"MDSZ" dataUsingEncoding:NSASCIIStringEncoding] options:0
                             range:NSMakeRange(variant,air-variant)];
    CHECK(sizeTag.location!=NSNotFound);
    reject(air+word(sizeTag.location+6)+24);
    reject(variant+word(variant+40)+12);
    reject(binding+4);
    reject(pairs+4);
    reject(render+4);
    for (NSString *tag in @[@"SPCI",@"AIRC",@"AIRP"]) {
        auto range=[data rangeOfData:[tag dataUsingEncoding:NSASCIIStringEncoding] options:0 range:NSMakeRange(0,data.length)];
        CHECK(range.location!=NSNotFound);
        reject(range.location);
    }
    CHECK([NSFileManager.defaultManager removeItemAtURL:url error:nullptr]);
    std::puts("PASS 13 binary archives, 927 modules, 19 invalid archive references");
    return 0;
}

static int verifyLibraries(xMetalDevice *device, NSURL *root)
{
    size_t files=0, regular=0, external=0, failures=0;
    std::set<std::string> paths;
    for (std::string path; std::getline(std::cin,path);) @autoreleasepool {
        CHECK(!path.empty() && paths.insert(path).second);
        NSError *error=nil;
        NSURL *url=[root URLByAppendingPathComponent:@(path.c_str())];
        auto library=[device newLibraryWithURL:url error:&error];
        if (!library || error || !library.catalog) {
            std::cerr << path << "\t" << (error.localizedDescription.UTF8String ?: "Missing catalog") << '\n';
            ++failures;
            continue;
        }
        ++files;
        std::set<std::string> names, symbols;
        for (const auto &entry:library.catalog->entries()) {
            auto &expected=entry.stage==xmetal::air::Stage::Extern ? symbols : names;
            CHECK(expected.insert(entry.name).second);
        }
        for (bool isExternal : {false,true}) {
            auto &expected=isExternal ? symbols : names;
            NSArray<NSString *> *entries=isExternal ? library.externFunctionNames : library.functionNames;
            for (NSString *name in entries) @autoreleasepool {
                CHECK(expected.erase(name.UTF8String)==1);
                auto fn=[library newFunctionWithName:name];
                if (!fn || fn.device!=device || ![fn.name isEqualToString:name]) {
                    std::cerr << path << "\t" << name.UTF8String << '\n';
                    ++failures;
                    continue;
                }
                if (isExternal) {
                    auto desc=[MTLFunctionDescriptor functionDescriptor];
                    desc.name=name;
                    auto other=[library newFunctionWithDescriptor:desc error:&error];
                    CHECK(other && !error && other.device==device && [other.name isEqualToString:name]);
                    CHECK(fn.functionType==MTLFunctionType(4) && other.functionType==fn.functionType);
                    ++external;
                } else ++regular;
            }
            CHECK(expected.empty());
        }
    }
    std::printf("libraries=%zu public=%zu external=%zu failures=%zu\n",files,regular,external,failures);
    return !std::cin.eof() || !files || failures;
}

static void verifyProbeInterpolation(NSURL *url)
{
    uint64_t addresses[8]{};
    unsigned launches=0;
    auto channel=std::make_unique<TimelineChannel>();
    channel->allow(2);
    channel->inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
        host.program(ib,0xa9b3);
        auto words=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
        uint64_t table=0;
        unsigned count=0;
        CHECK(ib2_test::walk(words,ib.bytes/4,[&](size_t,bool reg,unsigned key,const uint32_t *p,unsigned n) {
            if (reg && key==0xa9f8 && n==2) table=ib2_test::address(p);
            if (reg && key==0xaa00 && n==1) count=p[0];
            if (!reg && key==0x33) {
                CHECK(n==4 && p[1]==1 && p[2]==1 && p[3]==1 && table && count==8);
                auto d=reinterpret_cast<const uint32_t *>(host.translate(table,64*count,1));
                for (auto va:addresses) {
                    CHECK((d[0]|(uint64_t(d[1]&0x1ffff)<<32))==va);
                    d+=16;
                }
                ++launches;
            }
            return true;
        }));
    };
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(channel),session));
    auto device=[[xMetalDevice alloc] initWithSession:session];
    NSError *error=nil;
    auto lib=[device newLibraryWithURL:url error:&error];
    CHECK(lib && !error);
    NSString *name=@"re::generateInterpolatedSHCoefficients";
    auto fn=[lib newFunctionWithName:name];
    CHECK(fn && fn.functionType==MTLFunctionTypeKernel && fn.patchType==MTLPatchTypeNone);
    auto pso=[device newComputePipelineStateWithFunction:fn error:&error];
    CHECK(pso && !error);
    std::string why;
    auto shader=lib.catalog->compileGeneralCompute(XMETAL_A840_CHIP_ID,name.UTF8String,{},
        {64,1,1},64,{},{},false,why);
    CHECK(shader && sm8850gpu::compute::supportsGeneralCompute(*shader));
    const auto &bin=shader->binary();
    CHECK(bin.code_bytes && bin.buffer_count==8 && bin.buffers_written==0x60 && (bin.buffers_read&0x40));
    const auto &flag=shader->generalCompute().buffers.at(6);
    CHECK(flag.index==6 && flag.read && flag.write && flag.alignment==4 && flag.minimumBytes==4);
    auto queue=[device newCommandQueue];
    for (bool valid:{false,true}) @autoreleasepool {
        auto cmd=[queue commandBuffer];
        auto enc=[cmd computeCommandEncoder];
        [enc setComputePipelineState:pso];
        for (unsigned i=0;i<8;++i) {
            if (!valid && i==6) continue;
            auto buf=[device newBufferWithLength:256 options:MTLResourceStorageModeShared];
            CHECK(buf);
            memset(buf.contents,0,buf.length);
            if (!i) {
                const uint32_t extents[]={1,1,48};
                memcpy(buf.contents,extents,sizeof(extents));
            } else if (i==1) {
                const float probes[][4]={{0,0,0,0},{1,0,0,0},{0,1,0,0},{0,0,1,0}};
                memcpy(buf.contents,probes,sizeof(probes));
            } else if (i==2) {
                const uint16_t indices[]={0,1,2,3};
                memcpy(buf.contents,indices,sizeof(indices));
            } else if (i==4) {
                const float point[]={0.25f,0.25f,0.25f};
                memcpy(buf.contents,point,sizeof(point));
            }
            addresses[i]=buf.backing->gpuAddress();
            [enc setBuffer:buf offset:0 atIndex:i];
        }
        [enc dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
        [enc endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        if (valid && cmd.error) NSLog(@"CoreRE %@",cmd.error);
        CHECK((cmd.status==MTLCommandBufferStatusCompleted)==valid && bool(cmd.submittedFence)==valid);
        CHECK(launches==unsigned(valid));
    }
    puts("PASS CoreRE probe interpolation, atomic claim and 8 A840 buffers");
}

static void verifyDeepZoom(NSURL *root)
{
    using namespace xmetal::air;
    unsigned launches=0;
    uint64_t outputs[2]{};
    auto channel=std::make_unique<TimelineChannel>();
    channel->inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
        std::map<unsigned,uint32_t> regs;
        auto inspect=[&](auto &&self,uint64_t address,unsigned count,unsigned depth) -> void {
            CHECK(depth<3 && count && count<=0xfffff);
            auto *words=reinterpret_cast<const uint32_t *>(host.translate(address,count*4,1));
            CHECK(ib2_test::walk(words,count,[&](size_t,bool reg,unsigned key,const uint32_t *p,unsigned n) {
                if (reg) {
                    for (unsigned i=0;i<n;++i) regs[key+i]=p[i];
                } else if (key==0x3f) {
                    CHECK(n==3);
                    self(self,ib2_test::address(p),p[2],depth+1);
                } else if (key==0x33) {
                    CHECK(n==4 && p[1]==2 && p[2]==1 && p[3]==1);
                    CHECK(regs.at(0xaa00)==2 && regs.at(0xa9b1)==7);
                    CHECK(regs.at(0xa9d5)==32 && regs.at(0xa9d7)==16);
                    CHECK(regs.at(0xa9ba)==6);
                    const auto states=regs.at(0xa9e2)|(uint64_t(regs.at(0xa9e3))<<32);
                    auto *s=reinterpret_cast<const uint32_t *>(host.translate(states,16,1));
                    CHECK(s[0]==0x1242 && s[1]==0x80000000 && !s[2] && !s[3]);
                    const auto table=regs.at(0xa9f8)|(uint64_t(regs.at(0xa9f9))<<32);
                    auto *d=reinterpret_cast<const uint32_t *>(host.translate(table,128,1));
                    for (unsigned i=0;i<2;++i,d+=16) {
                        CHECK((d[0]|(uint64_t(d[1]&0x1ffff)<<32))==outputs[i]);
                        CHECK(d[2]==((64u>>i)|((32u>>i)<<15)));
                    }
                    ++launches;
                }
                return true;
            }));
        };
        inspect(inspect,ib.iova,ib.bytes/4,0);
    };
    channel->allow(8);
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(channel),session));
    auto device=[[xMetalDevice alloc] initWithSession:session];
    NSError *error=nil;
    auto library=[device newLibraryWithURL:[root URLByAppendingPathComponent:
        @"VideoProcessors/SuperResolutionV2.bundle/default.metallib"] error:&error];
    CHECK(library && !error);
    NSString *name=@"DeepZoomStandardReduceLowFreqDiffYUV";
    auto fn=[library newFunctionWithName:name];
    auto pso=[device newComputePipelineStateWithFunction:fn error:&error];
    CHECK(pso && !error && [pso imageblockMemoryLengthForDimensions:MTLSizeMake(32,32,1)]==8192);
    std::array<TextureFormat,128> formats{};
    formats[3]=TextureFormat::R16Float;
    formats[7]=TextureFormat::RG16Float;
    std::string detail;
    auto shader=library.catalog->compileGeneralCompute(XMETAL_A840_CHIP_ID,name.UTF8String,{},
        {16,16,1},64,formats,{},false,detail);
    CHECK(shader && sm8850gpu::compute::supportsGeneralCompute(*shader));
    const auto &layout=shader->generalCompute();
    CHECK(layout.subsampledImageblock && layout.sharedBytes==8192 && shader->binary().has_barrier);
    CHECK(layout.samples.size()==6 && layout.storages.size()==2 &&
          layout.storages[0].index==3 && layout.storages[1].index==7);
    CHECK(layout.samplers.size()==1 && layout.samplers[0].inlineBound && !layout.boundSamplerCount());
    const auto &sampler=layout.samplers[0].inlineSampler;
    CHECK(sampler.enabled && sampler.pixel && sampler.validPixel(InlineSampler::PixelMode::NearestEdge));
    formats[7]=TextureFormat::R16Float;
    CHECK(!library.catalog->compileGeneralCompute(XMETAL_A840_CHIP_ID,name.UTF8String,{},
        {16,16,1},64,formats,{},false,detail));
    auto queue=[device newCommandQueue];
    xMetalTexture *textures[8]{};
    for (unsigned i=0;i<8;++i) {
        const bool output=i%4==3;
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:i<4 ? MTLPixelFormatR16Float : MTLPixelFormatRG16Float
            width:i<4 ? 64 : 32 height:i<4 ? 32 : 16 mipmapped:NO];
        td.storageMode=output ? MTLStorageModePrivate : MTLStorageModeShared;
        td.usage=output ? MTLTextureUsageShaderWrite : MTLTextureUsageShaderRead;
        textures[i]=[device newTextureWithDescriptor:td];
        CHECK(textures[i]);
        if (output) outputs[i/4]=textures[i].backing->gpuAddress();
    }
    for (unsigned test=0;test<7;++test) @autoreleasepool {
        const bool valid=test==0 || test==6;
        const auto before=launches;
        auto cmd=[queue commandBuffer];
        auto enc=[cmd computeCommandEncoder];
        [enc setComputePipelineState:pso];
        if (test!=1) [enc setImageblockWidth:test==2 ? 16 : 32 height:32];
        for (unsigned i=0;i<8;++i)
            if (test!=3 || i!=7) [enc setTexture:textures[i] atIndex:i];
        if (test==4) [enc setTexture:textures[4] atIndex:7];
        [enc dispatchThreadgroups:MTLSizeMake(2,1,test==5 ? 2 : 1) threadsPerThreadgroup:MTLSizeMake(16,16,1)];
        [enc endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        if (valid && cmd.error) NSLog(@"DeepZoom %@",cmd.error);
        CHECK((cmd.status==MTLCommandBufferStatusCompleted)==valid &&
              bool(cmd.submittedFence)==valid && launches==before+unsigned(valid));
    }
    puts("PASS DeepZoom inline sampler, Y/UV imageblock, 2 PM4 dispatches and 5 rejected dispatches");
}

#if defined(XMETAL_LIBRARY_TRACE_TEST)
static int verifyVideoLibrary(xMetalDevice *device, NSURL *file)
{
    using namespace xmetal::libtrace;
    namespace lt = xmetal::libtrace;
    const auto bit = [](lt::Stage s) { return 1u << unsigned(s); };
    CHECK(stages.load() == 0);
    auto data = [NSData dataWithContentsOfURL:file];
    CHECK(data.length > 88);
    auto bytes = static_cast<const uint8_t *>(data.bytes);
    auto prefix = dispatch_data_create(bytes, 37, nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    auto tail = dispatch_data_create(bytes + 37, data.length - 37, nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    auto blob = dispatch_data_create_concat(prefix, tail);
    NSError *error = nil;
    auto first = [device newLibraryWithData:blob error:&error];
    CHECK(first && !error && first.functionNames.count == 17);
    auto second = [device newLibraryWithURL:file error:&error];
    CHECK(second && !error && second != first && first.catalog == second.catalog);
    for (NSString *name in first.functionNames) {
        auto lhs = [first newFunctionWithName:name];
        auto rhs = [second newFunctionWithName:name];
        CHECK(lhs && rhs && lhs.functionType == rhs.functionType);
    }
    NSMutableData *damaged = [data mutableCopy];
    static_cast<uint8_t *>([damaged mutableBytes])[first.catalog->entries().back().offset] ^= 1;
    auto damagedFile = [NSURL fileURLWithPath:[NSTemporaryDirectory()
        stringByAppendingPathComponent:NSUUID.UUID.UUIDString]];
    CHECK([damaged writeToURL:damagedFile atomically:YES]);
    for (unsigned retry = 0; retry < 2; ++retry)
        CHECK(![device newLibraryWithURL:damagedFile error:&error] && error.code == MTLLibraryErrorCompileFailure);
    CHECK([NSFileManager.defaultManager removeItemAtURL:damagedFile error:nullptr]);
    const auto wanted = bit(lt::Stage::Data) | bit(lt::Stage::URL) | bit(lt::Stage::Fresh) |
        bit(lt::Stage::Hit) | bit(lt::Stage::Thin22) | bit(lt::Stage::LegacyReady) |
        bit(lt::Stage::LegacyVertex) | bit(lt::Stage::LegacyFragment) | bit(lt::Stage::OtherStage) |
        bit(lt::Stage::AdoptFailed);
    CHECK(stages.load() == wanted);
    dispatch_apply(16, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^(size_t) {
        atImport();
        @autoreleasepool {
            auto probe = [device newLibraryWithData:blob error:nullptr];
            CHECK(probe && probe.catalog == first.catalog);
            CHECK(![probe newFunctionWithName:@"unlogged missing name"]);
        }
    });
    CHECK(stages.load() == (wanted | imported));
    auto invalid = dispatch_data_create([damaged bytes], data.length, nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    CHECK(![device newLibraryWithData:invalid error:&error] && error.code == MTLLibraryErrorCompileFailure);
    CHECK(![device newLibraryWithData:invalid error:nullptr]);
    CHECK(![device newLibraryWithData:prefix error:nullptr]);
    CHECK(![device newLibraryWithURL:[NSURL fileURLWithPath:@"/unlogged/missing.metallib"] error:nullptr]);
    CHECK(![device newLibraryWithURL:[NSURL URLWithString:@"https://example.invalid"] error:&error]);
    const auto late = bit(lt::Stage::Data) | bit(lt::Stage::URL) | bit(lt::Stage::Thin22) |
        bit(lt::Stage::Hit) | bit(lt::Stage::MissingFunction) | bit(lt::Stage::AdoptFailed) |
        bit(lt::Stage::DataInvalid) | bit(lt::Stage::MissingFile) | bit(lt::Stage::UnsupportedURL);
    CHECK(afterImport.load() == late);
    std::puts("PASS 17 legacy functions, disjoint dispatch data, URL pool reuse, 16 concurrent lookups, trace and failures");
    return 0;
}
#endif

int main(int argc, const char **argv)
{
    CHECK(argc == 2 || argc == 3);
    Events events;
    @autoreleasepool {
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::make_unique<HostChannel>(events), session));
        xMetalDevice *device = [[xMetalDevice alloc] initWithSession:std::move(session)];
        CHECK(device);
#if defined(XMETAL_LIBRARY_TRACE_TEST)
        if (argc == 3 && !strcmp(argv[1], "--video-library"))
            return verifyVideoLibrary(device, [NSURL fileURLWithPath:@(argv[2])]);
#endif
        if (argc == 3 && !strcmp(argv[1], "--system-archives"))
            return verifyArchives(device,[NSURL fileURLWithPath:@(argv[2]) isDirectory:YES]);
        if (argc == 3 && !strcmp(argv[1], "--verify-libraries"))
            return verifyLibraries(device,[NSURL fileURLWithPath:@(argv[2]) isDirectory:YES]);
        if (argc == 3 && !strcmp(argv[1], "--system-libraries")) {
            NSURL *root = [NSURL fileURLWithPath:@(argv[2]) isDirectory:YES];
            verifyDeepZoom(root);
            NSError *error = nil;
            auto empty = [device newLibraryWithURL:[root URLByAppendingPathComponent:
                @"Frameworks/Metal.framework/default.metallib"] error:&error];
            CHECK(empty && !error && !empty.functionNames.count && ![empty newFunctionWithName:@"missing"]);
            NSURL *url = [root URLByAppendingPathComponent:@"PrivateFrameworks/CoreRE.framework/default.metallib"];
            auto core = [device newLibraryWithURL:url error:&error];
            CHECK(core && !error && core.functionNames.count == 474);
            verifyProbeInterpolation(url);
            auto patch = [core newFunctionWithName:@"vsRealityPbrOpenSubdiv"];
            CHECK(patch && patch.patchType == MTLPatchTypeQuad && patch.patchControlPointCount == 16);
            CHECK(patch.vertexAttributes.count == 6);
            for (MTLVertexAttribute *a in patch.vertexAttributes) {
                CHECK(a.patchControlPointData == (a.attributeIndex < 3));
                CHECK(a.patchData == (a.attributeIndex >= 4));
            }
            NSURL *archiveURL=[root URLByAppendingPathComponent:@"PrivateFrameworks/CoreRE.framework/default-binaryarchive.metallib"];
            NSData *archive=[NSData dataWithContentsOfURL:archiveURL];
            CHECK(archive.length);
            NSData *saved=nil;
            uint8_t savedHash[CC_SHA256_DIGEST_LENGTH];
            @autoreleasepool {
                auto both=[device newLibraryWithURL:archiveURL error:&error];
                CHECK(both && !error && both.functionNames.count==528);
                auto bytes=dispatch_data_create(archive.bytes,archive.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
                auto memory=[device newLibraryWithData:bytes error:&error];
                CHECK(memory && !error && [memory.functionNames isEqual:both.functionNames]);
                for (NSString *name in @[@"vsRealityPbrOpenSubdiv",@"re::vertexfetch::fetchFromFloat4"]) {
                    auto a=[both newFunctionWithName:name];
                    auto b=[memory newFunctionWithName:name];
                    CHECK(a && b && a.functionType==b.functionType);
                    saved=[a xMetalAirBitcodeWithHash:savedHash];
                    CHECK(saved.length>=32 && [saved isEqual:[b xMetalAirBitcodeWithHash:nullptr]]);
                    uint8_t hash[CC_SHA256_DIGEST_LENGTH];
                    CHECK(CC_SHA256(saved.bytes,CC_LONG(saved.length),hash) && !memcmp(hash,savedHash,sizeof(hash)));
                }
            }
            uint8_t after[CC_SHA256_DIGEST_LENGTH];
            CHECK(CC_SHA256(saved.bytes,CC_LONG(saved.length),after) && !memcmp(after,savedHash,sizeof(after)));
            auto data = [NSMutableData dataWithContentsOfURL:url];
            NSRange tess = [data rangeOfData:[@"TESS" dataUsingEncoding:NSASCIIStringEncoding]
                options:0 range:NSMakeRange(0, data.length)];
            CHECK(tess.location != NSNotFound && NSMaxRange(tess) + 2 < data.length);
            auto &tag = static_cast<uint8_t *>(data.mutableBytes)[NSMaxRange(tess) + 2];
            CHECK(tag == 0x42);
            tag = 0x12;
            std::string reason;
            CHECK(!xmetal::air::Library::open(static_cast<const uint8_t *>(data.bytes), data.length, reason));
            CHECK(reason == "Directory/AIR patch mismatch");
            std::puts("PASS empty system library, CoreRE compute and quad patch, mismatched point count");
            return 0;
        }
        NSString *path = [NSString stringWithUTF8String:argv[1]];
        NSURL *file = [NSURL fileURLWithPath:[path stringByAppendingPathComponent:@"matrix.metallib"]];
        __strong xMetalLibrary *parallel[8] = {};
        auto output = parallel;
        dispatch_apply(8,dispatch_get_global_queue(QOS_CLASS_DEFAULT,0),^(size_t i) {
            @autoreleasepool {
                output[i] = [device newLibraryWithURL:file error:nullptr];
                CHECK([output[i] newFunctionWithName:@"increment"]);
            }
        });
        {
            NSMutableArray<NSURL *> *distinct = [NSMutableArray array];
            for (NSString *name in @[@"matrix.metallib", @"fragment.metallib", @"gradients.metallib", @"screen.metallib"]) {
                NSURL *candidate = [NSURL fileURLWithPath:[path stringByAppendingPathComponent:name]];
                if ([NSFileManager.defaultManager isReadableFileAtPath:candidate.path])
                    [distinct addObject:candidate];
            }
            if (distinct.count > 1) {
                const size_t n = distinct.count;
                std::vector<__strong xMetalLibrary *> loaded(n * 2, nil);
                auto *slots = loaded.data();
                dispatch_apply(n * 2, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^(size_t i) {
                    @autoreleasepool {
                        NSError *err = nil;
                        slots[i] = [device newLibraryWithURL:distinct[i % n] error:&err];
                        CHECK(slots[i] && !err && slots[i].catalog);
                    }
                });
                for (size_t i = 0; i < n; ++i) {
                    CHECK(loaded[i] != loaded[i + n]);
                    CHECK(loaded[i].catalog == loaded[i + n].catalog);
                    if (i > 0) CHECK(loaded[i].catalog != loaded[0].catalog);
                }
            }
        }
        NSError *error = [NSError errorWithDomain:NSCocoaErrorDomain code:1 userInfo:nil];
        xMetalLibrary *raw = [device newLibraryWithURL:file error:&error];
        CHECK(raw.device == device && !error && raw.functionNames.count == 13);
        verifyStitchInputs(device, raw);
        for (auto opened : parallel) CHECK(opened != raw && opened.catalog == raw.catalog);
        CHECK([raw.functionNames isEqual:[device newLibraryWithFile:file.path error:&error].functionNames] && !error);
        CHECK(![device newLibraryWithURL:[NSURL URLWithString:@"https://example.invalid/a"] error:&error]);
        CHECK([error.domain isEqual:MTLLibraryErrorDomain] && error.code == MTLLibraryErrorUnsupported);
        CHECK(![device newLibraryWithURL:[file URLByDeletingLastPathComponent] error:&error]);
        CHECK(error.code == MTLLibraryErrorUnsupported);
        NSString *root = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        NSURL *dir = [NSURL fileURLWithPath:[root stringByAppendingString:@".bundle"] isDirectory:YES];
        NSFileManager *fm = NSFileManager.defaultManager;
        CHECK([fm createDirectoryAtURL:dir withIntermediateDirectories:NO attributes:nil error:&error]);
        NSURL *lib = [dir URLByAppendingPathComponent:@"default.metallib"];
        auto descriptor=[MTLBinaryArchiveDescriptor new];
        descriptor.url=lib;
        auto rejectArchive=[&] {
            CHECK(![(id<MTLDevice>)device newBinaryArchiveWithDescriptor:descriptor error:&error]);
            CHECK([error.domain isEqual:MTLBinaryArchiveDomain] && error.code==MTLBinaryArchiveErrorInvalidFile);
        };
        rejectArchive();
        CHECK(![device newLibraryWithURL:lib error:&error] && error.code == MTLLibraryErrorFileNotFound);
        CHECK(!mkfifo(lib.fileSystemRepresentation, 0600));
        rejectArchive();
        CHECK(![device newLibraryWithURL:lib error:&error] && error.code == MTLLibraryErrorUnsupported);
        CHECK([fm removeItemAtURL:lib error:&error]);
        CHECK([fm copyItemAtURL:file toURL:lib error:&error]);
        NSBundle *bundle = [NSBundle bundleWithURL:dir];
        xMetalLibrary *copy = [device newDefaultLibraryWithBundle:bundle error:&error];
        CHECK(bundle && !error && [copy.functionNames isEqual:raw.functionNames]);
        auto changed = [NSMutableData dataWithContentsOfURL:lib];
        CHECK(changed.length == copy.catalog->archiveBytes());
        auto blob = dispatch_data_create(changed.bytes,changed.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        auto mapped = [device newLibraryWithData:blob error:&error];
        CHECK(mapped && !error && mapped != copy && mapped.catalog == copy.catalog);
        const auto offset = copy.catalog->entries().back().offset;
        CHECK(offset < changed.length);
        static_cast<uint8_t *>(changed.mutableBytes)[offset] ^= 1;
        auto mutatedBlob = dispatch_data_create(changed.bytes, changed.length, nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        CHECK(![device newLibraryWithData:mutatedBlob error:&error] && error.code == MTLLibraryErrorCompileFailure);
        auto mappedAgain = [device newLibraryWithData:blob error:&error];
        CHECK(mappedAgain && !error && mappedAgain != copy && mappedAgain.catalog == copy.catalog);
        CHECK([changed writeToURL:lib atomically:YES]);
        CHECK(![device newLibraryWithURL:lib error:&error] && error.code == MTLLibraryErrorCompileFailure);
        CHECK([[NSData data] writeToURL:lib atomically:YES]);
        CHECK(![device newLibraryWithURL:lib error:&error] && error.code == MTLLibraryErrorCompileFailure);
        rejectArchive();
        for (id invalid in @[@[], @{@"version":@1},
             @{@"format":@"xMetalBinaryArchive",@"version":@YES,@"entries":@[]},
             @{@"format":@"xMetalBinaryArchive",@"version":@1.0,@"entries":@[]},
             @{@"format":@"xMetalBinaryArchive",@"version":@1,@"entries":@[@1]},
             @{@"format":@"xMetalBinaryArchive",@"version":@1,@"entries":@[@""]}]) {
            auto bytes=[NSPropertyListSerialization dataWithPropertyList:invalid format:NSPropertyListBinaryFormat_v1_0
                                                                  options:0 error:&error];
            CHECK(bytes && [bytes writeToURL:lib atomically:YES]);
            rejectArchive();
        }
        CHECK([fm removeItemAtURL:dir error:&error]);
        for (NSString *name in copy.functionNames)
            CHECK([copy newFunctionWithName:name].device == device);
        if (argc == 3) {
            NSURL *system = [NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[2]]];
            using Clock = std::chrono::steady_clock;
            const auto us = [](Clock::time_point start) {
                return std::chrono::duration_cast<std::chrono::microseconds>(Clock::now()-start).count();
            };
            const auto started = Clock::now();
            xMetalLibrary *actual = [device newLibraryWithURL:system error:&error];
            const auto opened = us(started);
            if (!actual) NSLog(@"%@", error);
            CHECK(actual && !error && actual.device == device);
            NSUInteger counts[4] = {}, visible=0;
            unsigned unsupported = 0;
            CHECK(actual.catalog && actual.catalog->entries().size() == actual.functionNames.count);
            std::printf("Entry count %zu, selected AIR bytes %zu\n", size_t(actual.functionNames.count),
                        actual.catalog->archiveBytes());
            const auto reflect = Clock::now();
            for (NSString *name in actual.functionNames) {
                xMetalFunction *fn = [actual newFunctionWithName:name];
                if (!fn) { ++unsupported; continue; }
                CHECK(fn.device == device && [fn.name isEqual:name]);
                if (fn.functionType==MTLFunctionTypeVisible) { ++visible; continue; }
                CHECK(fn.functionType >= MTLFunctionTypeVertex && fn.functionType <= MTLFunctionTypeKernel);
                if (fn.patchType==MTLPatchTypeTriangle) {
                    CHECK(fn.patchControlPointCount==3 && fn.vertexAttributes.count>0);
                    for (MTLVertexAttribute *a in fn.vertexAttributes)
                        CHECK(a.patchControlPointData && !a.patchData);
                }
                ++counts[fn.functionType];
            }
            std::printf("Unsupported reflection %u, visible %zu\n", unsupported, size_t(visible));
            std::printf("System library functions with reflection %zu vertex, %zu fragment, %zu kernel\n",
                        size_t(counts[1]), size_t(counts[2]), size_t(counts[3]));
            std::printf("System first open %lld us, reflection %lld us\n",(long long)opened,(long long)us(reflect));
            unsigned templates=0, assignments=0, required=0;
            for (NSString *name in actual.functionNames) @autoreleasepool {
                auto fn=[actual newFunctionWithName:name];
                if (!fn.functionConstantsDictionary.count) continue;
                ++templates;
                auto desc=[MTLFunctionDescriptor functionDescriptor];
                desc.name=name;
                desc.specializedName=[name stringByAppendingString:@"-sdk"];
                desc.binaryArchives=@[];
                auto values=[MTLFunctionConstantValues new];
                desc.constantValues=values;
                bool needsValue=false;
                alignas(16) const uint32_t zeros[4]{};
                for (MTLFunctionConstant *c in fn.functionConstantsDictionary.allValues) {
                    CHECK(c.type==MTLDataTypeBool || c.type==MTLDataTypeUChar || c.type==MTLDataTypeUChar2 ||
                          c.type==MTLDataTypeUChar4 || c.type==MTLDataTypeUInt || c.type==MTLDataTypeUInt4 ||
                          c.type==MTLDataTypeFloat || c.type==MTLDataTypeFloat3 || c.type==MTLDataTypeInt ||
                          c.type==MTLDataTypeHalf || c.type==MTLDataTypeShort || c.type==MTLDataTypeUShort ||
                          c.type==MTLDataTypeUShort2);
                    needsValue|=c.required;
                    [values setConstantValue:zeros type:c.type atIndex:c.index];
                    ++assignments;
                }
                if (needsValue) {
                    CHECK(![actual newFunctionWithDescriptor:desc error:&error] && error);
                    ++required;
                }
                desc.constantValues=values;
                [values reset];
                auto function=[actual newFunctionWithDescriptor:desc error:&error];
                CHECK(function && !error && !function.functionConstantsDictionary.count &&
                      [function.name isEqual:desc.specializedName] && function.functionType==fn.functionType);
                if ([name isEqual:@"Flyover::flyover_bindless_vertex"] ||
                    [name isEqual:@"Flyover::flyover_bindless_fragment"] ||
                    [name isEqual:@"Flyover::splat_vertex"]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                    MTLArgument *reflection=nil;
                    auto enc=[function newArgumentEncoderWithBufferIndex:1 reflection:&reflection];
                    const NSUInteger fields=[name isEqual:@"Flyover::splat_vertex"] ? 3 : 4;
                    CHECK(enc && enc.encodedLength==fields*16384*8 && enc.alignment==8);
                    auto members=reflection.bufferStructType.members;
                    CHECK(members.count==fields);
                    for (NSUInteger i=0;i<fields;++i) {
                        MTLStructMember *m=members[i];
                        CHECK(m.argumentIndex==i*16384 && m.offset==i*16384*8);
                        // AIR wraps metal::array of pointers in a struct. The
                        // texture array is emitted directly without __elems.
                        MTLStructMember *array=m;
                        if (i<3) {
                            CHECK(m.dataType==MTLDataTypeStruct && m.structType.members.count==1);
                            array=[m.structType memberByName:@"__elems"];
                            CHECK(array && !array.offset && !array.argumentIndex);
                        }
                        CHECK(array.dataType==MTLDataTypeArray && array.arrayType.arrayLength==16384 &&
                              array.arrayType.argumentIndexStride==1 && !array.arrayType.stride &&
                              array.arrayType.elementType==(i==3 ? MTLDataTypeTexture : MTLDataTypePointer));
                    }
#pragma clang diagnostic pop
                }
            }
            std::printf("SDK descriptors %u templates, %u assignments, %u required omissions rejected\n",
                        templates,assignments,required);
            actual.label = @"first";
            for (unsigned i=0; i<3; ++i) @autoreleasepool {
                const auto begin = Clock::now();
                auto next = [device newLibraryWithURL:system error:&error];
                const auto read = us(begin);
                CHECK(next && !error && next != actual && !next.label && [next.functionNames isEqual:actual.functionNames]);
                CHECK(next.catalog == actual.catalog);
                const auto start = Clock::now();
                unsigned missing = 0;
                for (NSString *name in next.functionNames) if (![next newFunctionWithName:name]) ++missing;
                CHECK(missing == unsupported);
                std::printf("System reopen %lld us, reflection %lld us, shared=%u\n",
                            (long long)read,(long long)us(start),unsigned(actual.catalog == next.catalog));
            }
        }
    }
    CHECK(events.closes == 1 && !events.submissions);
    std::puts("PASS file, URL, bundle, unavailable input and independent library ownership");
}
