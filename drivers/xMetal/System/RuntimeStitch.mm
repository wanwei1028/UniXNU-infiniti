// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "RuntimeStitch.h"
#import <CoreFoundation/CoreFoundation.h>
#import <objc/runtime.h>
#include <CommonCrypto/CommonDigest.h>
#include <dispatch/dispatch.h>
#include <mach-o/dyld.h>
#include <mach-o/getsect.h>
#include <pthread.h>
#include <algorithm>
#include <array>
#include <atomic>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <list>
#include <map>
#include <mutex>
#include <set>
#include <string>
#include <string_view>
#include <vector>
#if defined(XMETAL_DRIVER_BUNDLE)
#include <os/log.h>
#endif

@interface xMetalFunction (StitchEntry)
@property(nonatomic, readonly, copy) NSString *entryName;
@end

@protocol xMetalStitchingDAG
- (NSString *)newDagStringWithGraphs:(NSArray<MTLFunctionStitchingGraph *> *)graphs;
@end

namespace {
using CodeGenReply = void (^)(int32_t status, const void *reply, size_t length, const char *message);
using CodeGenCreateFn = void *(*)(const char *);
using CodeGenBuildFn = void (*)(void *, void *, uint32_t, const void *, size_t, CodeGenReply);
using CacheKey = std::array<uint8_t, CC_SHA256_DIGEST_LENGTH>;

struct CompilerService {
    CFBundleRef bundle = nullptr;
    void *service = nullptr;
    CodeGenBuildFn build = nullptr;
    std::mutex lock;
};

id stitchError(NSError **out, MTLLibraryError code, NSString *reason)
{
    if (out) {
        *out = [NSError errorWithDomain:MTLLibraryErrorDomain
                                   code:code
                               userInfo:@{NSLocalizedDescriptionKey: reason}];
    }
    return nil;
}

void logStitchError([[maybe_unused]] const char *stage,
                    [[maybe_unused]] NSUInteger graphs,
                    [[maybe_unused]] NSUInteger funcs,
                    [[maybe_unused]] int32_t status,
                    [[maybe_unused]] const char *detail)
{
#if defined(XMETAL_DRIVER_BUNDLE)
    static std::atomic<unsigned> logged{0};
    if (logged.fetch_add(1, std::memory_order_relaxed) < 16) {
        os_log_error(OS_LOG_DEFAULT,
                     "xMetal stitch failed stage=%{public}s graphs=%{public}lu funcs=%{public}lu "
                     "status=%{public}d detail=%{public}s",
                     stage ?: "-",
                     (unsigned long)graphs,
                     (unsigned long)funcs,
                     status,
                     (detail && *detail) ? detail : "-");
    }
#endif
}

bool tryLoadCompilerBundle(const char *dirPath, CompilerService &out)
{
    if (!dirPath || !*dirPath) return false;
    CFStringRef pathStr = CFStringCreateWithCString(kCFAllocatorDefault, dirPath, kCFStringEncodingUTF8);
    if (!pathStr) return false;
    CFURLRef url = CFURLCreateWithFileSystemPath(kCFAllocatorDefault, pathStr, kCFURLPOSIXPathStyle, true);
    CFRelease(pathStr);
    if (!url) return false;
    CFBundleRef bundle = CFBundleCreate(kCFAllocatorDefault, url);
    CFRelease(url);
    if (!bundle) return false;
    if (!CFBundleLoadExecutable(bundle)) {
        CFRelease(bundle);
        return false;
    }
    void *createSym = CFBundleGetFunctionPointerForName(bundle, CFSTR("MTLCodeGenServiceCreate"));
    void *buildSym = CFBundleGetFunctionPointerForName(bundle, CFSTR("MTLCodeGenServiceBuildRequest"));
    if (!createSym || !buildSym) {
        CFRelease(bundle);
        return false;
    }
    auto createFn = reinterpret_cast<CodeGenCreateFn>(createSym);
    auto buildFn = reinterpret_cast<CodeGenBuildFn>(buildSym);
    void *service = createFn("xMetal");
    if (!service) {
        CFRelease(bundle);
        return false;
    }
    out.bundle = bundle; // Kept resident for process lifetime.
    out.service = service;
    out.build = buildFn;
    return true;
}

CompilerService &compilerService()
{
    static CompilerService state;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        static constexpr char kFramework[] = "/System/Library/PrivateFrameworks/MTLCompiler.framework";
        static constexpr char kPrefix[] = "/System/Library/PrivateFrameworks/MTLCompiler.framework/Versions/";
        static constexpr char kSuffix[] = "/MTLCompiler";
        constexpr size_t kPrefixLen = sizeof(kPrefix) - 1;
        constexpr size_t kSuffixLen = sizeof(kSuffix) - 1;

        std::set<std::string> tried;
        auto attempt = [&](const std::string &dir) -> bool {
            if (dir.empty() || !tried.insert(dir).second) return false;
            return tryLoadCompilerBundle(dir.c_str(), state);
        };

        // Prefer the exact version path recorded in loaded Metal.framework's __TEXT,__cstring
        // (avoids directory enumeration inside strict sandboxes and missing top-level symlinks).
        for (uint32_t i = 0, n = _dyld_image_count(); i < n; ++i) {
            const char *name = _dyld_get_image_name(i);
            if (!name || !std::strstr(name, "/Metal.framework/")) continue;
            const char *slash = std::strrchr(name, '/');
            if (!slash || std::strcmp(slash, "/Metal") != 0) continue;
            unsigned long size = 0;
            const auto *header = reinterpret_cast<const struct mach_header_64 *>(_dyld_get_image_header(i));
            const char *strings = header ? reinterpret_cast<const char *>(
                getsectiondata(header, "__TEXT", "__cstring", &size)) : nullptr;
            for (unsigned long at = 0; strings && at + kPrefixLen < size;) {
                const char *text = strings + at;
                const size_t len = strnlen(text, size - at);
                if (len > kPrefixLen + kSuffixLen &&
                    std::strncmp(text, kPrefix, kPrefixLen) == 0 &&
                    std::strcmp(text + len - kSuffixLen, kSuffix) == 0) {
                    if (attempt(std::string(text, len - kSuffixLen))) return;
                }
                at += len + 1;
            }
        }

        if (attempt(kFramework)) return;
        if (attempt(std::string(kFramework) + "/Versions/Current")) return;

        NSArray<NSString *> *entries = [[NSFileManager defaultManager]
            contentsOfDirectoryAtPath:@"/System/Library/PrivateFrameworks/MTLCompiler.framework/Versions"
                                error:nil];
        std::vector<unsigned long> versions;
        for (NSString *entry in entries) {
            const char *raw = entry.UTF8String;
            if (!raw || !*raw) continue;
            char *end = nullptr;
            const unsigned long v = std::strtoul(raw, &end, 10);
            if (v > 0 && end && *end == '\0') versions.push_back(v);
        }
        std::sort(versions.begin(), versions.end(), std::greater<unsigned long>());
        for (unsigned long v : versions) {
            if (attempt(std::string(kPrefix) + std::to_string(v))) return;
        }
    });
    return state;
}

void *runStitchBlock(void *ctx)
{
    @autoreleasepool {
        ((__bridge void (^)(void))ctx)();
    }
    return nullptr;
}

void runOnLargeStack(void (^body)(void))
{
    pthread_attr_t attr;
    pthread_t thread;
    if (pthread_attr_init(&attr) != 0) {
        body();
        return;
    }
    const bool started = (pthread_attr_setstacksize(&attr, 16u << 20) == 0) &&
                         (pthread_create(&thread, &attr, runStitchBlock, (__bridge void *)body) == 0);
    pthread_attr_destroy(&attr);
    if (started) {
        pthread_join(thread, nullptr);
    } else {
        body();
    }
}

class StitchCache {
    static constexpr size_t kMaxEntries = 64;
    static constexpr size_t kMaxBytes = 32u << 20;

    struct Entry {
        CacheKey key;
        NSData *metallib;
    };
    std::mutex lock_;
    std::list<Entry> lru_;
    std::map<CacheKey, std::list<Entry>::iterator> index_;
    size_t totalBytes_ = 0;

public:
    NSData *lookup(const CacheKey &key)
    {
        std::lock_guard<std::mutex> guard(lock_);
        auto it = index_.find(key);
        if (it == index_.end()) return nil;
        lru_.splice(lru_.begin(), lru_, it->second);
        return it->second->metallib;
    }

    void insert(const CacheKey &key, NSData *metallib)
    {
        if (!metallib || !metallib.length || metallib.length > kMaxBytes) return;
        std::lock_guard<std::mutex> guard(lock_);
        auto it = index_.find(key);
        if (it != index_.end()) {
            totalBytes_ -= it->second->metallib.length;
            it->second->metallib = metallib;
            totalBytes_ += metallib.length;
            lru_.splice(lru_.begin(), lru_, it->second);
        } else {
            lru_.push_front(Entry{key, metallib});
            index_[key] = lru_.begin();
            totalBytes_ += metallib.length;
        }
        while (lru_.size() > kMaxEntries || totalBytes_ > kMaxBytes) {
            auto last = std::prev(lru_.end());
            totalBytes_ -= last->metallib.length;
            index_.erase(last->key);
            lru_.erase(last);
        }
    }
};

StitchCache &stitchCache()
{
    static StitchCache cache;
    return cache;
}

struct ImageFilterArgumentSPI {
    uint64_t type;
    uint64_t operands[2];
};
struct ImageFilterFunctionInfoSPI {
    bool earlyOut;
    uint64_t argumentCount;
    const ImageFilterArgumentSPI *arguments;
};
static_assert(sizeof(ImageFilterArgumentSPI) == 24 && sizeof(ImageFilterFunctionInfoSPI) == 24,
              "MTLImageFilterFunctionInfoSPI layout");

NSData *compileWithMTLCompiler(uint32_t requestType, const std::vector<uint8_t> &request,
                               int32_t &replyStatus, NSString *__strong *outError)
{
    replyStatus = -1;
    if (outError) *outError = nil;
    CompilerService &compiler = compilerService();
    if (!compiler.service || !compiler.build) {
        if (outError) *outError = @"System Metal compiler (MTLCompiler.framework) is unavailable";
        return nil;
    }

    __block NSData *built = nil;
    __block NSString *failure = nil;
    __block int32_t statusOut = -1;
    __block bool called = false;
    {
        std::lock_guard<std::mutex> guard(compiler.lock);
        void *service = compiler.service;
        CodeGenBuildFn buildFn = compiler.build;
        const void *reqData = request.data();
        const size_t reqSize = request.size();
        runOnLargeStack(^{
            buildFn(service, nullptr, requestType, reqData, reqSize,
                    ^(int32_t status, const void *reply, size_t length, const char *message) {
                called = true;
                statusOut = status;
                uint32_t headerSize = 0, warningSize = 0;
                if (reply && length >= 16) {
                    std::memcpy(&headerSize, static_cast<const uint8_t *>(reply) + 8, 4);
                    std::memcpy(&warningSize, static_cast<const uint8_t *>(reply) + 12, 4);
                }
                if (status != 0 || !reply || length < 16 || headerSize < 16 ||
                    headerSize > length || warningSize > length - headerSize) {
                    failure = (message && *message)
                        ? [NSString stringWithUTF8String:message]
                        : [NSString stringWithFormat:@"Metal compiler request %u failed (status %d)",
                                                     requestType, status];
                    return;
                }
                const size_t payloadLen = length - headerSize - warningSize;
                const uint8_t *payload = static_cast<const uint8_t *>(reply) + headerSize + warningSize;
                if (payloadLen < 88 || std::memcmp(payload, "MTLB", 4) != 0) {
                    failure = @"Metal compiler returned an invalid AIR archive";
                    return;
                }
                built = [NSData dataWithBytes:payload length:payloadLen];
            });
        });
    }
    replyStatus = statusOut;
    if (!called) failure = @"Metal compiler did not reply";
    if (!built || failure) {
        if (outError) *outError = failure.length ? failure : @"Metal compilation failed";
        return nil;
    }
    return built;
}

// The type-14 request contains the archive symbols, while the DAG refers
// to MTLFunction.name. Resolve only FUNCTION operands, in one pass so
// swapped aliases cannot cascade. Leave graph and node identifiers intact.
// This does not specialize AIR containing unresolved function constants.
NSData *resolveStitchNames(NSData *data, NSArray<id<MTLFunction>> *functions)
{
    const auto symbol = [](NSString *name) -> std::string_view {
        if (!name.length) return {};
        const char *s = name.UTF8String;
        if (!s || std::strlen(s) != name.length) return {};
        std::string_view value(s);
        return value.find_first_not_of("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_$.-")
                   == std::string_view::npos ? value : std::string_view{};
    };
    std::map<std::string, std::string, std::less<>> archive;
    std::set<std::string> used;
    for (xMetalFunction *fn in functions) {
        const auto name = symbol(fn.name), entry = symbol(fn.entryName);
        if (name.empty() || entry.empty() || !archive.emplace(name, entry).second ||
            !used.emplace(entry).second) return nil;
    }
    const std::string_view src(static_cast<const char *>(data.bytes), data.length);
    constexpr std::string_view whitespace = " \t\r\n";
    constexpr std::string_view token = "FUNCTION";
    std::string result;
    size_t start = 0, cursor = 0;
    while ((cursor = src.find(token, cursor)) != src.npos) {
        const size_t pos = cursor;
        cursor += token.size();
        if (pos && std::string_view(" \t\r\n:,").find(src[pos - 1]) == src.npos) continue;
        auto open = src.find_first_not_of(whitespace, cursor);
        if (open == src.npos || src[open] != '(') continue;
        auto first = src.find_first_not_of(whitespace, open + 1);
        auto end = src.find_first_of(") \t\r\n", first);
        if (end == src.npos || first == end) return nil;
        auto close = src.find_first_not_of(whitespace, end);
        if (close == src.npos || src[close] != ')') return nil;
        auto it = archive.find(src.substr(first, end - first));
        if (it == archive.end() || first - start > UINT32_MAX - result.size()) return nil;
        result.append(src.data() + start, first - start);
        if (it->second.size() > UINT32_MAX - result.size()) return nil;
        result.append(it->second);
        cursor = close + 1;
        start = end;
    }
    if (!start || src.size() - start > UINT32_MAX - result.size()) return nil;
    result.append(src.data() + start, src.size() - start);
    return [NSData dataWithBytes:result.data() length:result.size()];
}

// The inherited _MTLDevice serializer expects _MTLFunction's opaque libraryData.
// Both entry points must submit xMetal's validated AIR slices directly.
id<MTLLibrary> stitchLibrary(xMetalDevice *device, NSString *dag, NSArray<id<MTLFunction>> *functions,
                             NSUInteger graphCount, NSError **error)
{
    NSData *dagUtf = [dag isKindOfClass:NSString.class]
        ? [dag dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO] : nil;
    if (!dagUtf.length || dagUtf.length > UINT32_MAX || std::memchr(dagUtf.bytes, 0, dagUtf.length)) {
        logStitchError("dag", graphCount, functions.count, 0, "empty or invalid DAG string");
        return stitchError(error, MTLLibraryErrorCompileFailure,
                           @"Stitched library requires valid DAG text");
    }

    struct FunctionBitcode {
        NSData *bytes;
        std::array<uint8_t, CC_SHA256_DIGEST_LENGTH> hash;
    };
    std::vector<FunctionBitcode> bitcodes;
    CacheKey cacheKey{};
    try {
        bitcodes.reserve(functions.count);
        bool aliases = false;
        CC_SHA256_CTX keyCtx;
        CC_SHA256_Init(&keyCtx);
        const uint32_t reqKind = 14u;
        CC_SHA256_Update(&keyCtx, &reqKind, sizeof(reqKind));
        const uint32_t dagLen = uint32_t(dagUtf.length);
        CC_SHA256_Update(&keyCtx, &dagLen, sizeof(dagLen));
        CC_SHA256_Update(&keyCtx, dagUtf.bytes, CC_LONG(dagUtf.length));
        const uint32_t fnCount = uint32_t(functions.count);
        CC_SHA256_Update(&keyCtx, &fnCount, sizeof(fnCount));
        for (id item in functions) {
            if (object_getClass(item) != xMetalFunction.class || [(xMetalFunction *)item device] != device) {
                logStitchError("function", graphCount, functions.count, 0, "foreign function");
                return stitchError(error, MTLLibraryErrorUnsupported,
                                   @"Stitched libraries require functions from this xMetal device");
            }
            xMetalFunction *fn = (xMetalFunction *)item;
            std::array<uint8_t, CC_SHA256_DIGEST_LENGTH> hash{};
            aliases |= ![fn.name isEqualToString:fn.entryName];
            NSError *bitcodeError = nil;
#if defined(XMETAL_DRIVER_BUNDLE)
            NSData *bc = [fn xMetalDAGBitcodeWithHash:hash.data() error:&bitcodeError];
#else
            NSData *bc = [fn xMetalAirBitcodeWithHash:hash.data()];
#endif
            if (!bc || !bc.length || bc.length > UINT32_MAX) {
                logStitchError("bitcode", graphCount, functions.count, int32_t(bitcodeError.code),
                               bitcodeError.localizedDescription.UTF8String ?: fn.name.UTF8String ?: "missing bitcode");
                return stitchError(error, MTLLibraryErrorUnsupported,
                                   @"Stitched function does not have AIR bitcode available");
            }
            const uint32_t bcLen = uint32_t(bc.length);
            CC_SHA256_Update(&keyCtx, &bcLen, sizeof(bcLen));
            CC_SHA256_Update(&keyCtx, hash.data(), CC_LONG(hash.size()));
            bitcodes.push_back({bc, hash});
        }
        if (aliases) {
            NSData *resolved = resolveStitchNames(dagUtf, functions);
            if (!resolved) {
                logStitchError("alias", graphCount, functions.count, 0, "ambiguous or missing function");
                return stitchError(error, MTLLibraryErrorCompileFailure,
                                   @"Invalid or ambiguous stitched function alias");
            }
            dagUtf = resolved;
            CC_SHA256_Update(&keyCtx, dagUtf.bytes, CC_LONG(dagUtf.length));
        }
        CC_SHA256_Final(cacheKey.data(), &keyCtx);
    } catch (const std::bad_alloc &) {
        logStitchError("alloc", graphCount, functions.count, 0, "out of memory");
        return stitchError(error, MTLLibraryErrorInternal, @"Could not allocate stitched library inputs");
    }

    NSData *metallib = stitchCache().lookup(cacheKey);
    if (!metallib) {
        CompilerService &compiler = compilerService();
        if (!compiler.service || !compiler.build) {
            logStitchError("compiler", graphCount, functions.count, 0, "MTLCompiler unavailable");
            return stitchError(error, MTLLibraryErrorUnsupported,
                               @"System Metal compiler (MTLCompiler.framework) is unavailable");
        }

        std::vector<uint8_t> request;
        try {
            size_t totalBytes = 4 + dagUtf.length + 1 + 8 + 24;
            for (const auto &bc : bitcodes) {
                if (bc.bytes.length > SIZE_MAX - 8 - totalBytes) {
                    logStitchError("size", graphCount, functions.count, 0, "request overflow");
                    return stitchError(error, MTLLibraryErrorInternal, @"Stitched request exceeds size limit");
                }
                totalBytes += 8 + bc.bytes.length;
            }
            request.reserve(totalBytes);
            auto pushWord = [&](uint32_t v) {
                const auto *b = reinterpret_cast<const uint8_t *>(&v);
                request.insert(request.end(), b, b + 4);
            };
            pushWord(0x64616720u); // 'dag '
            const auto *dagBytes = static_cast<const uint8_t *>(dagUtf.bytes);
            request.insert(request.end(), dagBytes, dagBytes + dagUtf.length);
            request.push_back(0);
            pushWord(0x6e756d66u); // 'numf'
            pushWord(uint32_t(bitcodes.size()));
            for (const auto &bc : bitcodes) {
                pushWord(0x62697463u); // 'bitc'
                pushWord(uint32_t(bc.bytes.length));
                const auto *b = static_cast<const uint8_t *>(bc.bytes.bytes);
                request.insert(request.end(), b, b + bc.bytes.length);
            }
            // Required trailing tagged slots on iOS 27 / macOS 27 MTLCompiler.
            pushWord(0x6e756d73u); // 'nums'
            pushWord(0u);
            pushWord(0x7074666du); // 'ptfm'
            pushWord(0u);
            pushWord(0x61726964u); // 'arid'
            pushWord(0u);
        } catch (const std::bad_alloc &) {
            logStitchError("pack", graphCount, functions.count, 0, "out of memory");
            return stitchError(error, MTLLibraryErrorInternal, @"Could not pack stitched compiler request");
        }

        int32_t replyStatus = -1;
        NSString *failure = nil;
        NSData *built = compileWithMTLCompiler(14u, request, replyStatus, &failure);
        if (!built) {
            NSString *reason = failure.length ? failure : @"Metal stitch compilation failed";
            logStitchError("codegen", graphCount, functions.count, replyStatus, reason.UTF8String);
            return stitchError(error, MTLLibraryErrorCompileFailure, reason);
        }
        metallib = built;
        stitchCache().insert(cacheKey, metallib);
    }

    dispatch_data_t airData = dispatch_data_create(metallib.bytes, metallib.length, nullptr, ^{ (void)metallib; });
    NSError *loadErr = nil;
    id<MTLLibrary> library = (id<MTLLibrary>)[device newLibraryWithData:airData error:&loadErr];
    if (!library) {
        logStitchError("load", graphCount, functions.count, loadErr ? int32_t(loadErr.code) : -1,
                       loadErr.localizedDescription.UTF8String);
        if (error) {
            *error = loadErr ?: [NSError errorWithDomain:MTLLibraryErrorDomain
                                                    code:MTLLibraryErrorCompileFailure
                                                userInfo:@{NSLocalizedDescriptionKey: @"Could not load stitched AIR library"}];
        }
        return nil;
    }
    if (error) *error = loadErr;
    return library;
}
} // namespace

@implementation xMetalDevice (RuntimeStitch)
- (nullable id<MTLLibrary>)newLibraryWithStitchedDescriptor:(MTLStitchedLibraryDescriptor *)descriptor
                                                      error:(NSError *_Nullable *_Nullable)error
{
    if (error) *error = nil;
    if (![descriptor isKindOfClass:MTLStitchedLibraryDescriptor.class]) {
        logStitchError("descriptor", 0, 0, 0, "invalid stitched library descriptor");
        return stitchError(error, MTLLibraryErrorUnsupported, @"Invalid stitched library descriptor");
    }
    if (@available(macOS 15.0, iOS 18.0, *)) {
        if (descriptor.binaryArchives.count &&
            (descriptor.options & MTLStitchedLibraryOptionFailOnBinaryArchiveMiss)) {
            return stitchError(error, MTLLibraryErrorFunctionNotFound,
                               @"Stitched library not found in binary archive");
        }
    }
    NSArray<MTLFunctionStitchingGraph *> *graphs = [descriptor.functionGraphs copy];
    NSArray<id<MTLFunction>> *functions = [descriptor.functions copy];
    if (!graphs.count || !functions.count || functions.count > UINT32_MAX) {
        logStitchError("inputs", graphs.count, functions.count, 0, "missing graphs or functions");
        return stitchError(error, MTLLibraryErrorUnsupported,
                           @"Stitched library requires non-empty graphs and functions");
    }

    Method dagMethod = class_getInstanceMethod(object_getClass(self), @selector(newDagStringWithGraphs:));
    const char *dagTypes = dagMethod ? method_getTypeEncoding(dagMethod) : nullptr;
    if (!dagTypes || std::strcmp(dagTypes, "@24@0:8@16") != 0) {
        logStitchError("dag-abi", graphs.count, functions.count, 0, "newDagStringWithGraphs unavailable");
        return stitchError(error, MTLLibraryErrorUnsupported,
                           @"Stitched library DAG generation is unavailable in this environment");
    }
    NSString *dag = [(id<xMetalStitchingDAG>)self newDagStringWithGraphs:graphs];
    return stitchLibrary(self, dag, functions, graphs.count, error);
}

- (nullable id<MTLLibrary>)newLibraryWithDAG:(NSString *)dag
                                    functions:(NSArray<id<MTLFunction>> *)functions
                                        error:(NSError *_Nullable *_Nullable)error
{
    if (error) *error = nil;
    NSArray *snapshot = [functions isKindOfClass:NSArray.class] ? [functions copy] : nil;
    if (!snapshot.count || snapshot.count > UINT32_MAX) {
        logStitchError("inputs", 0, snapshot.count, 0, "missing or invalid function list");
        return stitchError(error, MTLLibraryErrorUnsupported, @"Stitched library requires functions");
    }
    return stitchLibrary(self, dag, snapshot, 0, error);
}

- (nullable id<MTLLibrary>)newLibraryWithStitchedDescriptorSPI:(MTLStitchedLibraryDescriptor *)descriptor
                                                         error:(NSError *_Nullable *_Nullable)error
{
    return [self newLibraryWithStitchedDescriptor:descriptor error:error];
}

- (nullable id<MTLLibrary>)newLibraryWithStitchedDescriptor:(MTLStitchedLibraryDescriptor *)descriptor
                                   destinationBinaryArchive:(nullable id<MTLBinaryArchive>)archive
                                                      error:(NSError *_Nullable *_Nullable)error
{
    (void)archive;
    return [self newLibraryWithStitchedDescriptor:descriptor error:error];
}

- (void)newLibraryWithStitchedDescriptor:(MTLStitchedLibraryDescriptor *)descriptor
                       completionHandler:(MTLNewLibraryCompletionHandler)completionHandler
{
    if (!completionHandler)
        [NSException raise:NSInvalidArgumentException format:@"Missing library completion handler"];
    MTLStitchedLibraryDescriptor *copy = [descriptor isKindOfClass:MTLStitchedLibraryDescriptor.class]
        ? [descriptor copy] : nil;
    MTLNewLibraryCompletionHandler block = [completionHandler copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSError *error = nil;
        id<MTLLibrary> lib = [self newLibraryWithStitchedDescriptor:copy error:&error];
        block(lib, error);
    });
}

- (nullable id<MTLLibrary>)newLibraryWithCIFilters:(NSArray *)imageFilterFunctions
                           imageFilterFunctionInfo:(const void *)functionInfo
                                             error:(NSError *_Nullable *_Nullable)error
{
    if (error) *error = nil;
    const auto *infos = static_cast<const ImageFilterFunctionInfoSPI *>(functionInfo);
    if (![imageFilterFunctions isKindOfClass:NSArray.class] ||
        !imageFilterFunctions.count || imageFilterFunctions.count > UINT32_MAX || !infos) {
        logStitchError("ci-inputs", 0, [imageFilterFunctions isKindOfClass:NSArray.class] ? imageFilterFunctions.count : 0,
                       0, "missing filter functions or infos");
        return stitchError(error, MTLLibraryErrorCompileFailure,
                           @"Image filter linking requires non-empty functions and infos");
    }

    struct LinkedFilter {
        std::string name;
        uint32_t module;
        const ImageFilterFunctionInfoSPI *info;
    };
    struct ModuleSlice {
        NSData *bytes;
        std::array<uint8_t, CC_SHA256_DIGEST_LENGTH> hash;
    };

    std::vector<LinkedFilter> linked;
    std::vector<ModuleSlice> modules;
    size_t namesBytes = 0, infoBytes = 0;
    CacheKey cacheKey{};
    try {
        linked.reserve(imageFilterFunctions.count);
        CC_SHA256_CTX keyCtx;
        CC_SHA256_Init(&keyCtx);
        const uint32_t reqKind = 5u;
        const uint32_t fnCount = uint32_t(imageFilterFunctions.count);
        CC_SHA256_Update(&keyCtx, &reqKind, sizeof(reqKind));
        CC_SHA256_Update(&keyCtx, &fnCount, sizeof(fnCount));

        for (NSUInteger i = 0; i < imageFilterFunctions.count; ++i) {
            id item = imageFilterFunctions[i];
            if (object_getClass(item) != xMetalFunction.class || [(xMetalFunction *)item device] != self) {
                logStitchError("ci-function", 0, imageFilterFunctions.count, 0, "foreign function");
                return stitchError(error, MTLLibraryErrorCompileFailure,
                                   @"Image filter linking requires functions from this xMetal device");
            }
            xMetalFunction *fn = (xMetalFunction *)item;
            const ImageFilterFunctionInfoSPI &info = infos[i];
            if (info.argumentCount > 4096u || (info.argumentCount > 0 && !info.arguments)) {
                logStitchError("ci-args", 0, imageFilterFunctions.count, 0, "invalid filter argument array");
                return stitchError(error, MTLLibraryErrorCompileFailure,
                                   @"Image filter function info has an invalid argument array");
            }
            std::array<uint8_t, CC_SHA256_DIGEST_LENGTH> hash{};
            NSData *bitcode = [fn xMetalAirBitcodeWithHash:hash.data()];
            const char *name = fn.name.UTF8String;
            if (!bitcode || !bitcode.length || bitcode.length > UINT32_MAX || !name || !*name) {
                logStitchError("ci-bitcode", 0, imageFilterFunctions.count, 0,
                               (name && *name) ? name : "missing bitcode");
                return stitchError(error, MTLLibraryErrorCompileFailure,
                                   @"Image filter function lacks extractable AIR bitcode");
            }
            uint32_t moduleIdx = 0;
            while (moduleIdx < modules.size() &&
                   !(modules[moduleIdx].hash == hash && [modules[moduleIdx].bytes isEqualToData:bitcode])) {
                ++moduleIdx;
            }
            if (moduleIdx == modules.size()) {
                modules.push_back({bitcode, hash});
            }
            std::string fnName(name);
            const uint32_t nameLen = uint32_t(fnName.size());
            const uint32_t earlyOut = info.earlyOut ? 1u : 0u;
            const uint32_t argCount = uint32_t(info.argumentCount);
            CC_SHA256_Update(&keyCtx, &nameLen, sizeof(nameLen));
            CC_SHA256_Update(&keyCtx, fnName.data(), CC_LONG(fnName.size()));
            CC_SHA256_Update(&keyCtx, hash.data(), CC_LONG(hash.size()));
            CC_SHA256_Update(&keyCtx, &earlyOut, sizeof(earlyOut));
            CC_SHA256_Update(&keyCtx, &argCount, sizeof(argCount));
            for (uint64_t a = 0; a < info.argumentCount; ++a) {
                const uint32_t argWords[3] = {
                    uint32_t(info.arguments[a].type),
                    uint32_t(info.arguments[a].operands[0]),
                    uint32_t(info.arguments[a].operands[1]),
                };
                CC_SHA256_Update(&keyCtx, argWords, sizeof(argWords));
            }
            if (fnName.size() + 1u > SIZE_MAX - namesBytes ||
                12u + 12u * size_t(info.argumentCount) > SIZE_MAX - infoBytes) {
                logStitchError("ci-size", 0, imageFilterFunctions.count, 0, "metadata overflow");
                return stitchError(error, MTLLibraryErrorCompileFailure,
                                   @"Image filter link request exceeds size limit");
            }
            namesBytes += fnName.size() + 1u;
            infoBytes += 12u + 12u * size_t(info.argumentCount);
            linked.push_back({std::move(fnName), moduleIdx, &info});
        }
        CC_SHA256_Final(cacheKey.data(), &keyCtx);
    } catch (const std::bad_alloc &) {
        logStitchError("ci-alloc", 0, imageFilterFunctions.count, 0, "out of memory");
        return stitchError(error, MTLLibraryErrorInternal, @"Could not allocate image filter link inputs");
    }

    NSData *metallib = stitchCache().lookup(cacheKey);
    if (!metallib) {
        CompilerService &compiler = compilerService();
        if (!compiler.service || !compiler.build) {
            logStitchError("ci-compiler", 0, linked.size(), 0, "MTLCompiler unavailable");
            return stitchError(error, MTLLibraryErrorUnsupported,
                               @"System Metal compiler (MTLCompiler.framework) is unavailable");
        }

        auto align8 = [](size_t n) -> size_t { return (n + 7u) & ~size_t(7u); };
        if (namesBytes > UINT32_MAX - 0x20u || infoBytes > UINT32_MAX) {
            logStitchError("ci-size", 0, linked.size(), 0, "header overflow");
            return stitchError(error, MTLLibraryErrorCompileFailure,
                               @"Image filter functions do not fit one link request");
        }
        const size_t infoAt = 0x14u + align8(namesBytes);
        const size_t tableAt = align8(infoAt + infoBytes);
        size_t total = tableAt + 8u * modules.size();
        for (const auto &m : modules) {
            const size_t padded = align8(m.bytes.length);
            if (padded > UINT32_MAX || total > UINT32_MAX - padded) {
                logStitchError("ci-size", 0, linked.size(), 0, "request overflow");
                return stitchError(error, MTLLibraryErrorCompileFailure,
                                   @"Image filter functions do not fit one link request");
            }
            total += padded;
        }
        if (total > UINT32_MAX) {
            logStitchError("ci-size", 0, linked.size(), 0, "request exceeds 32-bit limit");
            return stitchError(error, MTLLibraryErrorCompileFailure,
                               @"Image filter functions do not fit one link request");
        }

        std::vector<uint8_t> request;
        try {
            request.assign(total, 0u);
        } catch (const std::bad_alloc &) {
            logStitchError("ci-pack", 0, linked.size(), 0, "out of memory");
            return stitchError(error, MTLLibraryErrorInternal, @"Could not pack image filter compiler request");
        }

        auto putU32 = [&](size_t at, uint32_t v) { std::memcpy(request.data() + at, &v, 4); };
        putU32(0x00u, uint32_t(linked.size()));
        putU32(0x04u, uint32_t(infoAt));
        putU32(0x08u, uint32_t(modules.size()));
        putU32(0x0cu, uint32_t(tableAt));
        size_t at = 0x14u;
        for (const auto &l : linked) {
            std::memcpy(request.data() + at, l.name.c_str(), l.name.size() + 1u);
            at += l.name.size() + 1u;
        }
        at = infoAt;
        for (const auto &l : linked) {
            putU32(at, l.info->earlyOut ? 1u : 0u);
            putU32(at + 4u, l.module);
            putU32(at + 8u, uint32_t(l.info->argumentCount));
            at += 12u;
            for (uint64_t a = 0; a < l.info->argumentCount; ++a) {
                putU32(at, uint32_t(l.info->arguments[a].type));
                putU32(at + 4u, uint32_t(l.info->arguments[a].operands[0]));
                putU32(at + 8u, uint32_t(l.info->arguments[a].operands[1]));
                at += 12u;
            }
        }
        size_t moduleAt = tableAt + 8u * modules.size();
        for (size_t m = 0; m < modules.size(); ++m) {
            putU32(tableAt + 8u * m, uint32_t(moduleAt));
            putU32(tableAt + 8u * m + 4u, uint32_t(modules[m].bytes.length));
            std::memcpy(request.data() + moduleAt, modules[m].bytes.bytes, modules[m].bytes.length);
            moduleAt += align8(modules[m].bytes.length);
        }

        int32_t replyStatus = -1;
        NSString *failure = nil;
        NSData *built = compileWithMTLCompiler(5u, request, replyStatus, &failure);
        if (!built) {
            NSString *reason = failure.length ? failure : @"MTLCompiler image filter link failed";
            logStitchError("ci-codegen", 0, linked.size(), replyStatus, reason.UTF8String);
            return stitchError(error, MTLLibraryErrorCompileFailure, reason);
        }
        metallib = built;
        stitchCache().insert(cacheKey, metallib);
    }

    dispatch_data_t airData = dispatch_data_create(metallib.bytes, metallib.length, nullptr, ^{ (void)metallib; });
    NSError *loadErr = nil;
    id<MTLLibrary> library = (id<MTLLibrary>)[self newLibraryWithData:airData error:&loadErr];
    if (!library) {
        logStitchError("ci-load", 0, linked.size(), loadErr ? int32_t(loadErr.code) : -1,
                       loadErr.localizedDescription.UTF8String);
        if (error) {
            *error = loadErr ?: [NSError errorWithDomain:MTLLibraryErrorDomain
                                                    code:MTLLibraryErrorCompileFailure
                                                userInfo:@{NSLocalizedDescriptionKey: @"Could not load linked image filter AIR library"}];
        }
        return nil;
    }
    return library;
}

- (nullable id<MTLLibrary>)newLibraryWithImageFilterFunctionsSPI:(NSArray *)imageFilterFunctions
                                         imageFilterFunctionInfo:(const void *)functionInfo
                                                           error:(NSError *_Nullable *_Nullable)error
{
    return [self newLibraryWithCIFilters:imageFilterFunctions imageFilterFunctionInfo:functionInfo error:error];
}

- (nullable id<MTLComputePipelineState>)newComputePipelineStateWithImageFilterFunctionsSPI:(NSArray *)imageFilterFunctions
                                                                   imageFilterFunctionInfo:(const void *)functionInfo
                                                                                     error:(NSError *_Nullable *_Nullable)error
{
    id<MTLLibrary> lib = [self newLibraryWithImageFilterFunctionsSPI:imageFilterFunctions
                                             imageFilterFunctionInfo:functionInfo
                                                               error:error];
    if (!lib) return nil;
    xMetalFunction *kernel = [(xMetalLibrary *)lib newFunctionWithName:@"ciKernelMain"];
    if (!kernel) {
        logStitchError("ci-kernel", 0, imageFilterFunctions.count, 0, "missing ciKernelMain");
        return stitchError(error, MTLLibraryErrorFunctionNotFound,
                           @"Linked image filter library has no ciKernelMain");
    }
    return (id<MTLComputePipelineState>)[self newComputePipelineStateWithFunction:kernel error:error];
}
@end
