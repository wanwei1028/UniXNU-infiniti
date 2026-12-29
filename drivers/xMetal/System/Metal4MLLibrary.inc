// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "Metal4MLLibrary.h"

namespace {
struct MLDirectory {
    int fd;
    explicit MLDirectory(int parent,const char *name) :
        fd(openat(parent,name,O_DIRECTORY|O_CLOEXEC|O_NOFOLLOW|O_RDONLY)) {}
    MLDirectory(const MLDirectory &)=delete;
    ~MLDirectory() {if (fd>=0) close(fd);}
    NSData *readData(const char *name,size_t limit) const {
        if (fd<0) return nil;
        int f=openat(fd,name,O_RDONLY|O_CLOEXEC|O_NOFOLLOW|O_NONBLOCK);
        if (f<0) return nil;
        struct stat a{},b{};
        NSMutableData *data=nil;
        if (!fstat(f,&a) && S_ISREG(a.st_mode) && a.st_size>0 && uint64_t(a.st_size)<=limit) {
            data=[NSMutableData dataWithLength:NSUInteger(a.st_size)];
            for (size_t n=0;n<data.length;) {
                auto bytes=pread(f,static_cast<uint8_t *>(data.mutableBytes)+n,data.length-n,off_t(n));
                if (bytes<0 && errno==EINTR) continue;
                if (bytes<=0) {data=nil;break;}
                n+=size_t(bytes);
            }
            if (fstat(f,&b) || !sameSnapshot(a,b)) data=nil;
        }
        close(f);
        return data;
    }
};

bool loadML4(NSURL *url,xmetal::ml::Program &program)
{
    // Open only fixed package members under the already opened directory.
    // No path, URL or runtime resource from the manifest is dereferenced.
    MLDirectory dir(AT_FDCWD,url.fileSystemRepresentation);
    NSData *manifest=dir.readData("manifest.json",65536);
    if (!manifest) return false;
    NSDictionary *root=[NSJSONSerialization JSONObjectWithData:manifest options:0 error:nil];
    if (![root isKindOfClass:NSDictionary.class]) return false;
    NSDictionary *package=root[@"mtlpackage"];
    if (![package isKindOfClass:NSDictionary.class] || ![package[@"pkgtype"] isEqual:@"MLLibrary"] ||
        ![package[@"version"] isEqual:@{@"major":@1,@"minor":@0,@"patch":@0}] ||
        ![package[@"content"] isEqual:@{@"mpspkgname":@"library.mpsgraphpackage"}]) return false;
    MLDirectory graph(dir.fd,"library.mpsgraphpackage");
    NSData *plist=graph.readData("manifest.plist",1<<20);
    if (!plist) return false;
    NSDictionary *description=[NSPropertyListSerialization propertyListWithData:plist options:NSPropertyListImmutable
                                                                         format:nil error:nil];
    if (![description isKindOfClass:NSDictionary.class]) return false;
    NSDictionary *versions=description[@"Package Version"];
    if (![versions isKindOfClass:NSDictionary.class] || versions.count!=1) return false;
    NSDictionary *meta=versions.allValues.firstObject;
    if (![meta isKindOfClass:NSDictionary.class] || ![meta[@"Original"] isEqual:@"original_model_0.mpsgraph"] ||
        ![meta[@"Original Module Serialized"] isEqual:@YES] ||
        ![meta[@"Original Resources Used"] isEqual:@[]]) return false;
    auto fb=graph.readData("reflection.fb",1<<20);
    auto binary=graph.readData("original_model_0.mpsgraph",16<<20);
    xmetal::ml::Reflection signature;
    return fb && binary && xmetal::ml::reflect(static_cast<const uint8_t *>(fb.bytes),fb.length,signature) &&
        xmetal::ml::decode(static_cast<const uint8_t *>(binary.bytes),binary.length,signature,program);
}
NSError *networkOnly4()
{
    return [NSError errorWithDomain:MTLLibraryErrorDomain code:MTLLibraryErrorUnsupported
        userInfo:@{NSLocalizedDescriptionKey:@"Use a machine learning pipeline for an MPS graph"}];
}
}

@implementation xMetal4MLLibrary
@synthesize device=_device,label=_label;
- (instancetype)initWithDevice:(xMetalDevice *)device package:(NSURL *)url error:(NSError **)error
{
    if (!(self=[super init])) return nil;
    _device=(id)device;
    try {
        auto graph=std::make_shared<xmetal::ml::Program>();
        if (!loadML4(url,*graph)) return (id)failure(error,MTLLibraryErrorCompileFailure,@"Invalid or unsupported Metal ML package");
        _program=std::move(graph);
    } catch (const std::bad_alloc &) {
        return (id)failure(error,MTLLibraryErrorInternal,@"Could not allocate the Metal ML graph");
    }
    return self;
}
- (NSArray<NSString *> *)functionNames {return @[@"main"];}
- (MTLLibraryType)type {return MTLLibraryTypeExecutable;}
- (NSString *)installName {return nil;}
- (NSArray<NSString *> *)externFunctionNames {return @[];}
- (id<MTLFunction>)newFunctionWithName:(NSString *)name {(void)name;return nil;}
- (MTLFunctionReflection *)reflectionForFunctionWithName:(NSString *)name {(void)name;return nil;}
- (id<MTLFunction>)newFunctionWithDescriptor:(MTLFunctionDescriptor *)d error:(NSError **)error
{(void)d;if (error) *error=networkOnly4();return nil;}
- (id<MTLFunction>)newIntersectionFunctionWithDescriptor:(MTLIntersectionFunctionDescriptor *)d error:(NSError **)error
{(void)d;if (error) *error=networkOnly4();return nil;}
- (id<MTLFunction>)newFunctionWithName:(NSString *)n constantValues:(MTLFunctionConstantValues *)v error:(NSError **)error
{(void)n;(void)v;if (error) *error=networkOnly4();return nil;}
- (void)newFunctionWithDescriptor:(MTLFunctionDescriptor *)d completionHandler:(void (^)(id<MTLFunction>,NSError *))done
{(void)d;dispatch_async(dispatch_get_global_queue(0,0),^{done(nil,networkOnly4());});}
- (void)newIntersectionFunctionWithDescriptor:(MTLIntersectionFunctionDescriptor *)d
                            completionHandler:(void (^)(id<MTLFunction>,NSError *))done
{(void)d;dispatch_async(dispatch_get_global_queue(0,0),^{done(nil,networkOnly4());});}
- (void)newFunctionWithName:(NSString *)n constantValues:(MTLFunctionConstantValues *)v
          completionHandler:(void (^)(id<MTLFunction>,NSError *))done
{(void)n;(void)v;dispatch_async(dispatch_get_global_queue(0,0),^{done(nil,networkOnly4());});}
- (id<MTLFunction>)newFunctionWithName:(NSString *)n constantValues:(MTLFunctionConstantValues *)v
                       pipelineLibrary:(id)pipelineLibrary error:(NSError **)error
{(void)n;(void)v;(void)pipelineLibrary;if (error) *error=networkOnly4();return nil;}
- (void)newFunctionWithName:(NSString *)n constantValues:(MTLFunctionConstantValues *)v
            pipelineLibrary:(id)pipelineLibrary completionHandler:(void (^)(id<MTLFunction>,NSError *))done
{(void)n;(void)v;(void)pipelineLibrary;if (!done) return;dispatch_async(dispatch_get_global_queue(0,0),^{done(nil,networkOnly4());});}
@end
