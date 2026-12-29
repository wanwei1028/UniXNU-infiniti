// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "../NativePrograms.hpp"
#include <xMetal/src/air2nir/StageCache.hpp>
#include <CommonCrypto/CommonHMAC.h>
#include <CommonCrypto/CommonDigest.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

@interface xMetalFunction (ArchiveInputs)
@property(nonatomic,readonly) xMetalLibrary *library;
@property(nonatomic,readonly) NSString *entryName;
@end
@interface xMetalLibrary (ArchiveInputs)
- (const xmetal::air::Library *)catalog;
@end
@interface xMetalComputePipelineState (ArchiveInputs)
- (BOOL)pinPrograms:(xmetal::driver::BorrowedResources::Programs &)programs;
@end
@interface xMetalRenderPipelineState (ArchiveInputs)
- (BOOL)pinPrograms:(xmetal::driver::BorrowedResources::Programs &)programs;
@end

@interface xMetal4PipelineDataSetSerializer : NSObject <MTL4PipelineDataSetSerializer>
@property(nonatomic,readonly) xMetalDevice *device;
@property(nonatomic,readonly) MTL4PipelineDataSetSerializerConfiguration configuration;
- (instancetype)initWithDevice:(xMetalDevice *)device descriptor:(MTL4PipelineDataSetSerializerDescriptor *)descriptor;
- (BOOL)record:(NSDictionary *)description stages:(NSArray *)stages;
@end

@interface xMetal4Archive : NSObject <MTL4Archive>
@property(atomic,copy) NSString *label;
@property(nonatomic,readonly) xMetalDevice *device;
@property(nonatomic,readonly) NSDictionary *records;
- (instancetype)initWithDevice:(xMetalDevice *)device URL:(NSURL *)url error:(NSError **)error;
@end

namespace archive4 {
using namespace xmetal::driver;
using Cache=xmetal::air::StageCache;
using Stage=xmetal::air::Stage;
using Programs=BorrowedResources::Programs;
constexpr auto binaries=MTL4PipelineDataSetSerializerConfigurationCaptureBinaries;
constexpr auto descriptors=MTL4PipelineDataSetSerializerConfigurationCaptureDescriptors;
constexpr NSUInteger maxBytes=64u<<20, maxEntries=4096, maxStage=1u<<20;

// StageCache's checksum detects corruption, but cannot authorize externally
// supplied executable code. Accept only records this process actually emitted.
// The key never leaves memory. A fresh driver process must rebuild its archive.
NSData *tag(NSData *payload)
{
    static const auto key=[] {
        std::array<uint8_t,32> bytes{};
        arc4random_buf(bytes.data(),bytes.size());
        return bytes;
    }();
    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256,key.data(),key.size(),payload.bytes,payload.length,digest);
    return [NSData dataWithBytes:digest length:sizeof(digest)];
}

NSData *readFile(NSURL *url,NSUInteger limit)
{
    if (![url isKindOfClass:NSURL.class] || !url.isFileURL || !url.fileSystemRepresentation ||
        (url.host.length && [url.host caseInsensitiveCompare:@"localhost"]!=NSOrderedSame)) return nil;
    int fd=open(url.fileSystemRepresentation,O_RDONLY|O_CLOEXEC|O_NOFOLLOW|O_NONBLOCK);
    if (fd<0) return nil;
    struct stat st{};
    NSData *result=nil;
    if (!fstat(fd,&st) && S_ISREG(st.st_mode) && st.st_size>0 && uint64_t(st.st_size)<=limit) {
        auto data=[NSMutableData dataWithLength:NSUInteger(st.st_size)];
        NSUInteger n=0;
        while (n<data.length) {
            auto count=read(fd,static_cast<uint8_t *>(data.mutableBytes)+n,data.length-n);
            if (count<0 && errno==EINTR) continue;
            if (count<=0) break;
            n+=NSUInteger(count);
        }
        if (n==data.length) result=data;
    }
    close(fd);
    return result;
}

NSDictionary *functionKey(xMetalFunction *f)
{
    const auto hash=f.library.catalog->archiveDigest();
    auto constants=[NSMutableArray array];
    if (auto variant=f.variant)
        for (const auto &c:variant->bindings)
            [constants addObject:@[@(c.index),@(uint32_t(c.type)),@(c.bits),@(c.extra[0]),@(c.extra[1]),@(c.extra[2])]];
    return @{@"library":[[NSData dataWithBytes:hash.data() length:hash.size()] base64EncodedStringWithOptions:0],
             @"function":f.entryName,@"type":@(f.functionType),@"specialized":@(f.variant!=nullptr),
             @"constants":constants};
}

NSDictionary *pipelineKey(MTL4PipelineDescriptor *p,xMetalFunction *first,xMetalFunction *second)
{
    auto key=[NSMutableDictionary dictionaryWithDictionary:@{@"validation":@(p.options.shaderValidation),
                                                             @"reflection":@(p.options.shaderReflection)}];
    if (!second) {
        auto d=(MTL4ComputePipelineDescriptor *)p;
        if (linked4(d.staticLinkingDescriptor)) return nil;
        auto size=d.requiredThreadsPerThreadgroup;
        key[@"compute"]=functionKey(first);
        key[@"required"]=@[@(size.width),@(size.height),@(size.depth)];
        key[@"maxThreads"]=@(d.maxTotalThreadsPerThreadgroup);
        key[@"multiple"]=@(d.threadGroupSizeIsMultipleOfThreadExecutionWidth);
        key[@"indirect"]=@(d.supportIndirectCommandBuffers);
        if ([d respondsToSelector:@selector(forwardProgressUsage)]) key[@"progress"]=@(d.forwardProgressUsage);
        if ([d respondsToSelector:@selector(contentionRelief)]) key[@"relief"]=@(d.contentionRelief);
        if ([d respondsToSelector:@selector(optimizeForPersistentKernel)]) key[@"persistent"]=@(d.optimizeForPersistentKernel);
    } else {
        auto d=(MTL4RenderPipelineDescriptor *)p;
        if (linked4(d.fragmentStaticLinkingDescriptor) || d.inputPrimitiveTopology==MTLPrimitiveTopologyClassPoint) return nil;
        key[@"vertex"]=functionKey(first);
        key[@"fragment"]=functionKey(second);
        key[@"raster"]=@[@(d.rasterSampleCount),@(d.alphaToCoverageState),@(d.alphaToOneState),
            @(d.rasterizationEnabled),@(d.maxVertexAmplificationCount),@(d.inputPrimitiveTopology),
            @(d.colorAttachmentMappingState),@(d.supportIndirectCommandBuffers)];
        auto colors=[NSMutableArray array], attributes=[NSMutableArray array], layouts=[NSMutableArray array];
        for (NSUInteger i=0;i<8;++i) {
            auto a=d.colorAttachments[i];
            [colors addObject:@[@(a.pixelFormat),@(a.blendingState),@(a.sourceRGBBlendFactor),
                @(a.sourceAlphaBlendFactor),@(a.destinationRGBBlendFactor),@(a.destinationAlphaBlendFactor),
                @(a.rgbBlendOperation),@(a.alphaBlendOperation),@(a.writeMask)]];
        }
        if (d.vertexDescriptor) for (NSUInteger i=0;i<31;++i) {
            auto a=d.vertexDescriptor.attributes[i];
            auto b=d.vertexDescriptor.layouts[i];
            if (a.format!=MTLVertexFormatInvalid) [attributes addObject:@[@(i),@(a.format),@(a.offset),@(a.bufferIndex)]];
            if (b.stride || b.stepFunction!=MTLVertexStepFunctionPerVertex || b.stepRate!=1)
                [layouts addObject:@[@(i),@(b.stride),@(b.stepFunction),@(b.stepRate)]];
        }
        key[@"colors"]=colors;
        key[@"attributes"]=attributes;
        key[@"layouts"]=layouts;
    }
    return [key copy];
}

NSData *keyData(NSDictionary *description)
{
    return description ? [NSJSONSerialization dataWithJSONObject:description options:NSJSONWritingSortedKeys error:nil] : nil;
}

// The existing validated Mesa variant codec operates on directory slots. Give
// each stage a private, empty directory without shared cache fallbacks. The
// data set owns the complete slot bytes, never a path into a live stage cache.
struct Slot {
    NSURL *dir=nil,*url=nil;
    std::shared_ptr<Cache> cache;
    Slot()
    {
        auto path=[NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
        if (!path.fileSystemRepresentation || mkdir(path.fileSystemRepresentation,0700)) return;
        dir=[NSURL fileURLWithPath:path isDirectory:YES];
        // A zero digest in an empty set selects way zero of set zero.
        url=[dir URLByAppendingPathComponent:@"000.stage"];
        cache=Cache::open(path.fileSystemRepresentation,{},{});
    }
    ~Slot()
    {
        cache.reset();
        if (url) unlink(url.fileSystemRepresentation);
        if (dir) rmdir(dir.fileSystemRepresentation);
    }
};

bool sameCode(const xmetal::air::Shader &a,const xmetal::air::Shader &b)
{
    auto &x=a.binary(), &y=b.binary();
    return x.chip_id==y.chip_id && x.stage==y.stage && x.code && y.code && x.code_bytes && x.code_bytes==y.code_bytes &&
        !memcmp(x.code,y.code,x.code_bytes);
}

enum class Profile : unsigned { Direct=1, Variant, Graphics, Compact, LinkAIR };

// A visible/intersection symbol has no independent dispatch ABI. Its binary
// is the exact relocatable AIR consumed by the pipeline linker. Bind it to
// the complete library digest, specialization and exported name. Never pass
// these bytes to the executable shader decoder.
NSData *linkInput(xMetalFunction *f)
{
    auto catalog=f.library.catalog;
    const char *name=f.entryName.UTF8String;
    if (!catalog || !name) return nil;
    auto stage=f.functionType==MTLFunctionTypeVisible ? Stage::Visible : Stage::Intersection;
    for (const auto &entry:catalog->entries()) if (entry.name==name && entry.stage==stage) {
        if (!entry.size || entry.size>maxStage || entry.offset>catalog->archiveBytes() ||
            entry.size>catalog->archiveBytes()-entry.offset) return nil;
        return [NSData dataWithBytes:catalog->archiveData()+entry.offset length:entry.size];
    }
    return nil;
}

bool decode(Cache &cache,Stage stage,Profile profile,ProgramSet &out)
{
    if (stage==Stage::Kernel) {
        if (profile!=Profile::Direct && profile!=Profile::Variant) return false;
        out.directBuffers=profile==Profile::Direct;
        out.primary=cache.readCompute({},out.directBuffers ? Cache::ComputeKind::DirectBuffers :
                                                            Cache::ComputeKind::VariantBuffers);
    } else {
        if (profile!=Profile::Graphics && profile!=Profile::Compact) return false;
        out.directGraphics=profile==Profile::Graphics;
        out.primary=cache.read({},stage,&out.controls);
    }
    return out.primary && out.primary->stage()==stage;
}

NSDictionary *encode(const ProgramSet &p,Stage stage)
{
    if (!p.primary || p.primary->stage()!=stage || p.bgra || p.wide || p.fp16 || !p.smallerGroups.empty()) return nil;
    Slot slot;
    if (!slot.cache) return nil;
    auto &shader=*p.primary;
    Profile profile;
    if (stage==Stage::Kernel) {
        if (!shader.elementBytes() || shader.reduction().threads || shader.vectorReduction()!=xmetal::air::VectorReduction::None)
            return nil;
        profile=p.directBuffers ? Profile::Direct : Profile::Variant;
        slot.cache->writeCompute({},p.directBuffers ? Cache::ComputeKind::DirectBuffers :
                                                       Cache::ComputeKind::VariantBuffers,shader);
    } else {
        // Compact AIR may carry a named varying outside the native variant.
        // Never publish a stage without all of its linkage information.
        if (!shader.varying().empty()) return nil;
        profile=p.directGraphics ? Profile::Graphics : Profile::Compact;
        slot.cache->write({},shader,&p.controls);
    }
    ProgramSet probe;
    if (!decode(*slot.cache,stage,profile,probe) || !sameCode(*probe.primary,shader)) return nil;
    auto data=readFile(slot.url,maxStage);
    return data ? @{@"profile":@(unsigned(profile)),@"data":data} : nil;
}

LiveProgram restore(NSDictionary *record,xMetalFunction *f,Stage stage)
{
    Slot slot;
    NSData *data=record[@"data"];
    if (!slot.cache || ![data writeToURL:slot.url options:NSDataWritingWithoutOverwriting error:nil] ||
        chmod(slot.url.fileSystemRepresentation,0600)) return {};
    ProgramSet restored;
    const auto profile=Profile([record[@"profile"] unsignedIntValue]);
    if (!decode(*slot.cache,stage,profile,restored) ||
        restored.primary->binary().chip_id!=f.device.chipID) return {};
    auto *cache=f.variant ? &f.variant->programs : f.library.nativePrograms;
    auto install=[&](ProgramSet &out) {
        out.primary=std::move(restored.primary);
        out.directBuffers=restored.directBuffers;
        out.controls=std::move(restored.controls);
        return true;
    };
    const char *name=f.entryName.UTF8String;
    auto program=restored.directGraphics ? cache->getDirectGraphics(stage,name,install) : cache->get(stage,name,install);
    // Another PSO may still own the same immutable cache entry.
    if (!program || !program->primary || program->directBuffers!=restored.directBuffers ||
        program->directGraphics!=restored.directGraphics ||
        (restored.primary && !sameCode(*program->primary,*restored.primary))) return {};
    return program;
}

bool valid(xMetalDevice *device,MTL4CompilerTaskOptions *options)
{
    if (options.lookupArchives && ![options.lookupArchives isKindOfClass:NSArray.class]) return false;
    for (xMetal4Archive *a in options.lookupArchives)
        if (object_getClass(a)!=xMetal4Archive.class || a.device!=device) return false;
    return true;
}

struct Task {
    NSDictionary *key=nil;
    Programs pinned;
    xMetal4PipelineDataSetSerializer *serializer=nil;
    bool begin(xMetal4PipelineDataSetSerializer *s,xMetal4Archive *strict,MTL4CompilerTaskOptions *options,
               MTL4PipelineDescriptor *d,xMetalFunction *first,xMetalFunction *second,NSError **error)
    {
        if (!s && !strict && !options.lookupArchives.count) return true;
        serializer=s;
        key=pipelineKey(d,first,second);
        auto bytes=keyData(key);
        // Pin the exact entries until the PSO factory consumes them. It
        // validates the normal render and compute limits on a cache hit.
        if (bytes) for (xMetal4Archive *a in (strict ? @[strict] : options.lookupArchives)) {
            NSArray *stages=a.records[bytes];
            if (!stages) continue;
            auto firstProgram=restore(stages[0],first,second ? Stage::Vertex : Stage::Kernel);
            auto secondProgram=second ? restore(stages[1],second,Stage::Fragment) : LiveProgram{};
            if (!firstProgram || (second && !secondProgram)) {
                compileError4(error,@"Invalid archived Metal 4 shader program",MTLLibraryErrorCompileFailure);
                return false;
            }
            pinned.push_back(firstProgram);
            if (second) pinned.push_back(secondProgram);
            return true;
        }
        if (strict || (s && !bytes)) {
            compileError4(error,strict ? @"Metal 4 archive miss" : @"Unsupported pipeline data set descriptor");
            return false;
        }
        return true;
    }
    id finish(id state,NSError **error)
    {
        if (!state || (!serializer && pinned.empty())) return state;
        Programs programs;
        if ((!pinned.empty() || (serializer.configuration&binaries)) &&
            (![state pinPrograms:programs] || (!pinned.empty() && programs!=pinned)))
            return compileError4(error,@"Archived stage mismatch");
        if (!serializer) return state;
        auto stages=[NSMutableArray array];
        if (serializer.configuration&binaries) {
            const bool render=key[@"vertex"]!=nil;
            if (programs.size()!=(render ? 2u : 1u)) return compileError4(error,@"No fixed shader variants to archive");
            for (size_t i=0;i<programs.size();++i) {
                auto stage=encode(*programs[i],render ? (i ? Stage::Fragment : Stage::Vertex) : Stage::Kernel);
                if (!stage) return compileError4(error,@"Could not serialize this Metal 4 shader variant");
                [stages addObject:stage];
            }
        }
        if (![serializer record:key stages:stages]) return compileError4(error,@"Metal 4 data set limit exceeded");
        return state;
    }
};
}

@implementation xMetal4PipelineDataSetSerializer {
    NSMutableDictionary *_entries;
    NSUInteger _bytes;
}
- (instancetype)initWithDevice:(xMetalDevice *)device descriptor:(MTL4PipelineDataSetSerializerDescriptor *)d
{
    if (!device || ![d isKindOfClass:MTL4PipelineDataSetSerializerDescriptor.class] ||
        (d.configuration&~(archive4::binaries|archive4::descriptors)) || !(self=[super init]))
        return nil;
    _device=device;
    // SDK 27.3 reports 0 for its default descriptor, enabling script capture.
    _configuration=d.configuration ?: archive4::descriptors;
    _entries=[NSMutableDictionary dictionary];
    return self;
}

- (BOOL)record:(NSDictionary *)description stages:(NSArray *)stages
{
    auto key=archive4::keyData(description);
    if (!key) return NO;
    @synchronized (self) {
        if (_entries[key]) return YES;
        NSUInteger bytes=key.length;
        for (NSDictionary *stage in stages) bytes+=[stage[@"data"] length];
        if (_entries.count>=archive4::maxEntries || bytes>archive4::maxBytes-_bytes) return NO;
        _entries[key]=@{@"descriptor":description,@"stages":[stages copy]};
        _bytes+=bytes;
        return YES;
    }
}

- (BOOL)serializeAsArchiveAndFlushToURL:(NSURL *)url error:(NSError **)error
{
    if (error) *error=nil;
    if (!(_configuration&archive4::binaries) || ![url isKindOfClass:NSURL.class] || !url.isFileURL) {
        compileError4(error,@"Expected binary capture and a file URL");
        return NO;
    }
    @synchronized (self) {
        auto payload=@{@"format":@"xMetal4Archive",@"version":@2,@"chip":@(_device.chipID),
                       @"pid":@(getpid()),@"entries":_entries.allValues};
        NSData *data=[NSPropertyListSerialization dataWithPropertyList:payload format:NSPropertyListBinaryFormat_v1_0
                                                              options:0 error:error];
        if (!data) return NO;
        if (data.length>archive4::maxBytes-CC_SHA256_DIGEST_LENGTH) {
            compileError4(error,@"Metal 4 archive size limit exceeded");
            return NO;
        }
        auto signedData=[NSMutableData dataWithData:archive4::tag(data)];
        [signedData appendData:data];
        if (![signedData writeToURL:url options:NSDataWritingAtomic error:error]) return NO;
        [_entries removeAllObjects];
        _bytes=0;
        return YES;
    }
}

- (NSData *)serializeAsPipelinesScriptWithError:(NSError **)error
{
    if (error) *error=nil;
    if (!(_configuration&archive4::descriptors)) return compileError4(error,@"Descriptor capture is disabled");
    @synchronized (self) {
        auto pipelines=[NSMutableArray arrayWithCapacity:_entries.count];
        for (NSDictionary *item in _entries.allValues) [pipelines addObject:item[@"descriptor"]];
        return [NSJSONSerialization dataWithJSONObject:@{@"format":@"xMetal4PipelineScript",@"version":@1,
                                                          @"pipelines":pipelines}
                                               options:NSJSONWritingSortedKeys error:error];
    }
}
@end

namespace archive4 {
NSDictionary *openArchive(xMetalDevice *device,NSURL *url)
{
    NSData *data=readFile(url,maxBytes);
    if (data.length<=CC_SHA256_DIGEST_LENGTH) return nil;
    auto payload=[data subdataWithRange:NSMakeRange(CC_SHA256_DIGEST_LENGTH,data.length-CC_SHA256_DIGEST_LENGTH)];
    auto actual=tag(payload);
    if (timingsafe_bcmp(actual.bytes,data.bytes,CC_SHA256_DIGEST_LENGTH)) return nil;
    NSDictionary *root=[NSPropertyListSerialization propertyListWithData:payload options:NSPropertyListImmutable
                                                                  format:nil error:nil];
    if (![root isKindOfClass:NSDictionary.class] || ![root[@"format"] isEqual:@"xMetal4Archive"] ||
        ![root[@"version"] isEqual:@2] || ![root[@"chip"] isEqual:@(device.chipID)] ||
        ![root[@"pid"] isEqual:@(getpid())]) return nil;
    NSArray *entries=root[@"entries"];
    if (![entries isKindOfClass:NSArray.class] || entries.count>maxEntries) return nil;
    auto records=[NSMutableDictionary dictionaryWithCapacity:entries.count];
    for (NSDictionary *entry in entries) {
        if (![entry isKindOfClass:NSDictionary.class]) return nil;
        NSDictionary *descriptor=entry[@"descriptor"];
        NSArray *stages=entry[@"stages"];
        if (![descriptor isKindOfClass:NSDictionary.class] || ![stages isKindOfClass:NSArray.class] ||
            stages.count!=((descriptor[@"compute"] || descriptor[@"binaryFunction"]) ? 1u : 2u)) return nil;
        for (NSDictionary *stage in stages)
            if (![stage isKindOfClass:NSDictionary.class] || ![stage[@"data"] isKindOfClass:NSData.class] ||
                ![stage[@"profile"] isKindOfClass:NSNumber.class] || ![stage[@"data"] length] ||
                [stage[@"data"] length]>maxStage ||
                (bool(descriptor[@"binaryFunction"])!=([stage[@"profile"] unsignedIntegerValue]==unsigned(Profile::LinkAIR))))
                return nil;
        auto bytes=keyData(descriptor);
        if (!bytes || records[bytes]) return nil;
        records[bytes]=stages;
    }
    return [records copy];
}
}
