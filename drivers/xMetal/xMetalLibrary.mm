// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "xMetalLibrary.h"
#import "System/Compilation.h"
#import "xMetalRender.h"
#import "xMetalScanout.hpp"
#import "xMetalResourceID.h"
#import "xMetalSampler.h"
#import <objc/runtime.h>
#import "System/LibraryStorage.hpp"
#include "System/LibraryTrace.hpp"
namespace lt = xmetal::libtrace;
#import "System/RuntimeStitch.h"
#if defined(XMETAL_DRIVER_BUNDLE)
#import "System/StitchSpecialization.hpp"
#endif
#import "System/FunctionTables.h"
#import "System/BindingReflection.h"
#import "System/TextureSlices.hpp"
#import "System/AccelerationAccess.hpp"
#import "RecordedWork.hpp"
#import "xMetalIndirect.h"
#import "PassDescriptors.hpp"
#include "NativeCompute.hpp"
#include "NativeImage.hpp"
#include "A840VectorReduction.hpp"
#include "NativeInline.hpp"
#include "NativeSampler.hpp"
#include <array>
#include "NativeTextureFormat.hpp"
#import "System/Private420.h"
#include "NativePrograms.hpp"
#include "StageDiagnostics.hpp"
#include "A840Compute.hpp"
#include "A840IndirectCompute.hpp"
#include "A840GeneralCompute.hpp"
#include "xMetalAir.hpp"
#include <algorithm>
#include <atomic>
#include <CommonCrypto/CommonDigest.h>
#include <map>
#include <memory>
#include <cstring>
#include <new>
#include <type_traits>
#if defined(XMETAL_DRIVER_BUNDLE)
#include <os/log.h>
#endif
#if TARGET_OS_IOS
#include <cerrno>
#include <dirent.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <stdlib.h>
#include <string_view>
#include <sys/stat.h>
#include <unistd.h>
extern "C" int sandbox_check(pid_t pid, const char *operation, int type, ...);
#endif

using namespace xmetal::driver;
namespace air = xmetal::air;
namespace profiles = xmetal::profiles;

namespace {
constexpr NSUInteger maxBufferSlots = 31, maxTextureSlots = air::GeneralComputeLayout::maxSamples;

sm8850gpu::compute::Limits computeLimits(xMetalDevice *device)
{
    auto *session = device.session;
    if (!session) return {};
    return sm8850gpu::compute::limits(session->info());
}

void fail(NSError **out, MTLLibraryError error, NSString *reason)
{
    if (out) *out = [NSError errorWithDomain:MTLLibraryErrorDomain code:error
                                    userInfo:@{NSLocalizedDescriptionKey: reason}];
}

#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_LIBRARY_TRACE_TEST)
enum class AdoptFormat : unsigned { Other, MTLB22, MTLB27, MTLB29, Count };

AdoptFormat adoptFormat(const uint8_t *bytes, size_t length)
{
    if (length >= 16 && bytes && !std::memcmp(bytes, "MTLB", 4) &&
        bytes[6] == 2 && !bytes[7] && !bytes[9]) {
        if (bytes[8] == 2) return AdoptFormat::MTLB22;
        if (bytes[8] == 7) return AdoptFormat::MTLB27;
        if (bytes[8] == 9) return AdoptFormat::MTLB29;
    }
    return AdoptFormat::Other;
}

void noteAdoptFailure(bool fromData, AdoptFormat format, air::LibraryFailure failure)
{
    static constexpr const char *formats[]{"other", "mtlb-2.2", "mtlb-2.7", "mtlb-2.9"};
    static constexpr const char *reasons[]{nullptr, "container", "header", "directory", "function-record",
        "module", "integrity", "bitstream", "semantics", "external-module", "internal"};
    static_assert(std::size(formats) == unsigned(AdoptFormat::Count));
    static_assert(std::size(reasons) == unsigned(air::LibraryFailure::Count) && std::size(reasons) <= 32);
    if (failure == air::LibraryFailure::None || unsigned(failure) >= std::size(reasons)) return;

    // Some players open libraries during warmup, before video import.
    // Record each input/format/reason once without exposing archive contents.
    static std::atomic<uint32_t> seen[2][std::size(formats)]{};
    auto &reported = seen[fromData][unsigned(format)];
    const uint32_t bit = 1u << unsigned(failure);
    if ((reported.load(std::memory_order_relaxed) & bit) ||
        (reported.fetch_or(bit, std::memory_order_relaxed) & bit)) return;
    const char *input = fromData ? "data" : "url";
#if defined(XMETAL_DRIVER_BUNDLE)
    os_log(OS_LOG_DEFAULT, "xMetal library adopt-failed input=%{public}s format=%{public}s reason=%{public}s",
           input, formats[unsigned(format)], reasons[unsigned(failure)]);
#else
    std::fprintf(stderr, "xMetal library adopt-failed input=%s format=%s reason=%s\n",
                 input, formats[unsigned(format)], reasons[unsigned(failure)]);
#endif
}
#endif

template<typename E, typename = void> struct HasStageExtern : std::false_type {};
template<typename E> struct HasStageExtern<E, std::void_t<decltype(E::Extern)>> : std::true_type {};

template<typename E> constexpr bool isExternStage(E s)
{
    if constexpr (HasStageExtern<E>::value) return s == E::Extern;
    else { (void)s; return false; }
}

template<typename E, typename = void> struct HasConstFloat : std::false_type {};
template<typename E> struct HasConstFloat<E, std::void_t<decltype(E::Float)>> : std::true_type {};
template<typename E, typename = void> struct HasConstHalf : std::false_type {};
template<typename E> struct HasConstHalf<E, std::void_t<decltype(E::Half)>> : std::true_type {};
template<typename E, typename = void> struct HasConstUShort : std::false_type {};
template<typename E> struct HasConstUShort<E, std::void_t<decltype(E::UShort)>> : std::true_type {};

template<typename E> constexpr MTLDataType constantDataType(E t)
{
    if constexpr (HasConstFloat<E>::value) if (t == E::Float) return MTLDataTypeFloat;
    if constexpr (HasConstHalf<E>::value) if (t == E::Half) return MTLDataTypeHalf;
    if constexpr (HasConstUShort<E>::value) if (t == E::UShort) return MTLDataTypeUShort;
    switch (t) {
    case E::Bool: return MTLDataTypeBool;
    case E::UInt: return MTLDataTypeUInt;
    case E::Int: return MTLDataTypeInt;
    case E::Int2: return MTLDataTypeInt2;
    case E::Int3: return MTLDataTypeInt3;
    case E::Int4: return MTLDataTypeInt4;
    case E::UInt2: return MTLDataTypeUInt2;
    case E::UInt3: return MTLDataTypeUInt3;
    case E::UInt4: return MTLDataTypeUInt4;
    case E::Float2: return MTLDataTypeFloat2;
    case E::Float3: return MTLDataTypeFloat3;
    case E::Float4: return MTLDataTypeFloat4;
    case E::Half2: return MTLDataTypeHalf2;
    case E::Half3: return MTLDataTypeHalf3;
    case E::Half4: return MTLDataTypeHalf4;
    case E::Short: return MTLDataTypeShort;
    case E::Short2: return MTLDataTypeShort2;
    case E::UShort2: return MTLDataTypeUShort2;
    case E::UShort3: return MTLDataTypeUShort3;
    case E::UShort4: return MTLDataTypeUShort4;
    case E::Long: return MTLDataTypeLong;
    case E::ULong: return MTLDataTypeULong;
    case E::Char: return MTLDataTypeChar;
    case E::UChar: return MTLDataTypeUChar;
    case E::UChar2: return MTLDataTypeUChar2;
    case E::UChar4: return MTLDataTypeUChar4;
    default: break;
    }
    switch (uint8_t(t)) {
    case uint8_t(MTLDataTypeFloat): return MTLDataTypeFloat;
    case uint8_t(MTLDataTypeHalf): return MTLDataTypeHalf;
    case uint8_t(MTLDataTypeUShort): return MTLDataTypeUShort;
    default: return MTLDataTypeNone;
    }
}

void logSpecializeNil([[maybe_unused]] const char *stage, [[maybe_unused]] NSString *name,
                      [[maybe_unused]] size_t constants, [[maybe_unused]] NSError *err,
                      [[maybe_unused]] const char *reason)
{
#if defined(XMETAL_DRIVER_BUNDLE)
    static std::atomic<unsigned> logged{0};
    if (logged.fetch_add(1, std::memory_order_relaxed) < 16) {
        const char *fnName = (name && [name isKindOfClass:NSString.class] && name.UTF8String)
            ? name.UTF8String : "-";
        const char *detail = (reason && *reason) ? reason
            : (err.localizedDescription.UTF8String ?: "-");
        os_log_error(OS_LOG_DEFAULT,
                     "xMetal specialize nil stage=%{public}s name=%{public}s constants=%{public}zu "
                     "err=%{public}ld reason=%{public}s",
                     stage ?: "-", fnName, constants, err ? (long)err.code : 0L, detail);
    }
#endif
}

void logComputePSONil([[maybe_unused]] id function, [[maybe_unused]] NSError *err,
                      [[maybe_unused]] const char *reason)
{
#if defined(XMETAL_DRIVER_BUNDLE)
    static std::atomic<unsigned> logged{0};
    if (logged.fetch_add(1, std::memory_order_relaxed) < 16) {
        NSString *name = [function isMemberOfClass:xMetalFunction.class] ? [(xMetalFunction *)function name] : nil;
        const char *fnName = (name && name.UTF8String) ? name.UTF8String : "-";
        const char *detail = (reason && *reason) ? reason
            : (err.localizedDescription.UTF8String ?: "-");
        os_log_error(OS_LOG_DEFAULT,
                     "xMetal computePSO nil name=%{public}s reason=%{public}s",
                     fnName, detail);
    }
#endif
}

void logIndirectLayout([[maybe_unused]] const air::IndirectComputeLayout &layout)
{
#if defined(XMETAL_DRIVER_BUNDLE)
    const uint32_t signature = (uint32_t(layout.buffers.size()) & 0xffu) |
        ((uint32_t(layout.samples.size()) & 0xffu) << 8) |
        ((uint32_t(layout.storages.size()) & 0xffu) << 16) | (1u << 24);
    static std::atomic<uint32_t> seen[8]{};
    for (auto &slot : seen) {
        uint32_t empty = 0;
        if (!slot.compare_exchange_strong(empty, signature, std::memory_order_relaxed)) {
            if (empty == signature) return;
            continue;
        }
        os_log(OS_LOG_DEFAULT,
               "xMetal indirect compute layout bufs=%{public}zu samples=%{public}zu storages=%{public}zu",
               layout.buffers.size(), layout.samples.size(), layout.storages.size());
        return;
    }
#endif
}

void logIndirectFailure([[maybe_unused]] const char *stage, [[maybe_unused]] IOReturn status,
                        [[maybe_unused]] MTLSize local, [[maybe_unused]] uint32_t bufs,
                        [[maybe_unused]] uint32_t samples, [[maybe_unused]] uint32_t storages,
                        [[maybe_unused]] uint32_t fmt0 = 0, [[maybe_unused]] uint32_t fmt1 = 0,
                        [[maybe_unused]] uint32_t usage = 0)
{
#if defined(XMETAL_DRIVER_BUNDLE)
    static std::atomic<uint32_t> reports{0};
    if (reports.fetch_add(1, std::memory_order_relaxed) < 8) {
        os_log_error(OS_LOG_DEFAULT,
                     "xMetal indirect compute failed stage=%{public}s status=%{public}x "
                     "local=%{public}lux%{public}lux%{public}lu slots=%{public}u/%{public}u/%{public}u "
                     "fmts=%{public}u/%{public}u usage=%{public}x",
                     stage, unsigned(status),
                     (unsigned long)local.width, (unsigned long)local.height, (unsigned long)local.depth,
                     bufs, samples, storages, fmt0, fmt1, usage);
    }
#endif
}

void logGeneralLayout([[maybe_unused]] const air::GeneralComputeLayout &layout)
{
#if defined(XMETAL_DRIVER_BUNDLE)
    const uint64_t signature = uint64_t(layout.buffers.size()) |
        (uint64_t(layout.sampleCount()) << 6) | (uint64_t(layout.storages.size()) << 27) |
        (uint64_t(layout.samplers.size()) << 33) | (uint64_t(layout.threadgroupMemory.size()) << 41) |
        (UINT64_C(1) << 46);
    static std::atomic<uint64_t> seen[8]{};
    for (auto &slot : seen) {
        uint64_t empty = 0;
        if (!slot.compare_exchange_strong(empty, signature, std::memory_order_relaxed)) {
            if (empty == signature) return;
            continue;
        }
        os_log(OS_LOG_DEFAULT,
               "xMetal general compute layout bufs=%{public}zu samples=%{public}zu storages=%{public}zu "
               "samplers=%{public}zu tg=%{public}zu",
               layout.buffers.size(), size_t(layout.sampleCount()), layout.storages.size(),
               layout.samplers.size(), layout.threadgroupMemory.size());
        return;
    }
#endif
}

void logGeneralFailure([[maybe_unused]] const char *stage, [[maybe_unused]] IOReturn status,
                       [[maybe_unused]] MTLSize local, [[maybe_unused]] uint32_t bufs,
                       [[maybe_unused]] uint32_t samples, [[maybe_unused]] uint32_t storages,
                       [[maybe_unused]] uint32_t samplers = 0, [[maybe_unused]] uint32_t fmt0 = 0,
                       [[maybe_unused]] BOOL nonUniform = NO)
{
#if defined(XMETAL_DRIVER_BUNDLE)
    static std::atomic<uint32_t> reports{0};
    if (reports.fetch_add(1, std::memory_order_relaxed) < 8) {
        os_log_error(OS_LOG_DEFAULT,
                     "xMetal general compute failed stage=%{public}s status=%{public}x "
                     "local=%{public}lux%{public}lux%{public}lu slots=%{public}u/%{public}u/%{public}u/%{public}u "
                     "fmt0=%{public}u nonUniform=%{public}d",
                     stage, unsigned(status),
                     (unsigned long)local.width, (unsigned long)local.height, (unsigned long)local.depth,
                     bufs, samples, storages, samplers, fmt0, int(nonUniform));
    }
#endif
}

#if TARGET_OS_IOS
bool isBackboardd()
{
    constexpr char daemon[] = "/usr/libexec/backboardd";
    char executable[sizeof(daemon)];
    uint32_t size = sizeof(executable);
    if (!_NSGetExecutablePath(executable, &size) && !std::strcmp(executable, daemon)) return true;
    const char *prog = getprogname();
    return prog && !std::strcmp(prog, "backboardd");
}

bool isSharedMobileCaches(const char *raw)
{
    if (!raw) return false;
    std::string_view path(raw);
    while (path.size() > 1 && path.back() == '/') path.remove_suffix(1);
    return path == "/var/mobile/Library/Caches" || path == "/private/var/mobile/Library/Caches";
}

std::string canonicalSandboxPath(const std::string &path)
{
    if (path.rfind("/var/", 0) == 0 || path == "/var") {
        return "/private" + path;
    }
    return path;
}

bool sandboxAllowsCacheWrite(const std::string &path)
{
    constexpr int kSandboxFilterPath = 1;
    constexpr int kSandboxCheckNoReport = 0x40000000;
    if (sandbox_check(getpid(), nullptr, 0) != 1) {
        return true;
    }
    const std::string canon = canonicalSandboxPath(path);
    std::string probe = canon;
    struct stat st{};
    bool exists = (stat(probe.c_str(), &st) == 0);
    while (!exists && probe.size() > 1) {
        const size_t slash = probe.find_last_of('/');
        if (slash == std::string::npos || slash == 0) {
            probe = "/";
        } else {
            probe.resize(slash);
        }
        exists = (stat(probe.c_str(), &st) == 0);
    }
    if (!exists) {
        return false;
    }
    if (sandbox_check(getpid(), "file-write-data", kSandboxFilterPath | kSandboxCheckNoReport, probe.c_str()) != 0) {
        return false;
    }
    if (probe != canon &&
        sandbox_check(getpid(), "file-write-create", kSandboxFilterPath | kSandboxCheckNoReport, probe.c_str()) != 0) {
        return false;
    }
    return true;
}

bool probeWritableCacheDir(const std::string &path, mode_t mode)
{
    if (path.empty() || path[0] != '/') return false;
    const std::string canon = canonicalSandboxPath(path);
    if (!sandboxAllowsCacheWrite(canon)) return false;
    if (mkdir(canon.c_str(), mode) != 0 && errno != EEXIST) return false;
    int dfd = openat(AT_FDCWD, canon.c_str(), O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (dfd < 0) return false;
    struct stat st{};
    const uid_t me = geteuid();
    if (fstat(dfd, &st) != 0 || !S_ISDIR(st.st_mode) || st.st_uid != me || (st.st_mode & 0022)) {
        close(dfd);
        return false;
    }
    if ((mode & 0077) == 0 && (st.st_mode & 0077) != 0) {
        if (fchmod(dfd, 0700) != 0 || fstat(dfd, &st) != 0 ||
            !S_ISDIR(st.st_mode) || st.st_uid != me || (st.st_mode & 0077) != 0) {
            close(dfd);
            return false;
        }
    }
    if (!(st.st_mode & S_IWUSR)) {
        close(dfd);
        return false;
    }
    char probe[32];
    snprintf(probe, sizeof(probe), ".probe.%08x", arc4random());
    int fd = openat(dfd, probe, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0600);
    if (fd < 0) {
        close(dfd);
        return false;
    }
    close(fd);
    unlinkat(dfd, probe, 0);
    close(dfd);
    return true;
}

struct StageCachePaths {
    std::string primary;
    std::vector<std::string> fallbacks;
};

const StageCachePaths &resolvedStageCachePaths()
{
    static StageCachePaths paths;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const auto defaults = air::Library::defaultGraphicsCacheFallbacks();
        std::vector<std::string> extras;
        auto addFallback = [&](const std::string &p) {
            if (p.empty() || p[0] != '/') return;
            if (p == paths.primary) return;
            if (std::find(extras.begin(), extras.end(), p) == extras.end()) extras.push_back(p);
        };
        NSURL *cache = [NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject;
        if (cache && isBackboardd() && isSharedMobileCaches(cache.fileSystemRepresentation)) {
            NSURL *bbDir = [cache URLByAppendingPathComponent:@"com.apple.backboardd" isDirectory:YES];
            const char *bbPath = bbDir.fileSystemRepresentation;
            struct stat st{};
            if (bbPath && ((!mkdir(bbPath, 0755) || errno == EEXIST) && !stat(bbPath, &st) && S_ISDIR(st.st_mode))) {
                if (st.st_uid == geteuid() && (st.st_mode & 0777) != 0755) (void)chmod(bbPath, 0755);
                NSURL *bbCache = [bbDir URLByAppendingPathComponent:@"org.unixnu.xmetal" isDirectory:YES];
                const char *leafPath = bbCache.fileSystemRepresentation;
                struct stat leafSt{};
                if (leafPath && (!mkdir(leafPath, 0755) || errno == EEXIST) &&
                    !stat(leafPath, &leafSt) && S_ISDIR(leafSt.st_mode)) {
                    if (leafSt.st_uid == geteuid() && (leafSt.st_mode & 0777) != 0755) (void)chmod(leafPath, 0755);
                    std::string dirPath(leafPath);
                    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                        DIR *dir = opendir(dirPath.c_str());
                        if (!dir) return;
                        const int dfd = dirfd(dir);
                        const uid_t me = geteuid();
                        while (const struct dirent *ent = readdir(dir)) {
                            const char *n = ent->d_name;
                            const size_t len = std::strlen(n);
                            if (len <= 6 || std::strcmp(n + len - 6, ".stage")) continue;
                            struct stat fst{};
                            if (!fstatat(dfd, n, &fst, AT_SYMLINK_NOFOLLOW) &&
                                S_ISREG(fst.st_mode) && fst.st_uid == me && (fst.st_mode & 0777) == 0600)
                                (void)fchmodat(dfd, n, 0644, AT_SYMLINK_NOFOLLOW);
                        }
                        closedir(dir);
                    });
                    paths.primary = leafPath;
                }
            }
        }
        std::vector<std::string> candidates;
        auto pushCandidate = [&](const char *raw) {
            if (!raw || raw[0] != '/') return;
            std::string p(raw);
            if (std::find(candidates.begin(), candidates.end(), p) == candidates.end())
                candidates.push_back(std::move(p));
        };
        if (paths.primary.empty()) {
            if (cache) pushCandidate([cache URLByAppendingPathComponent:@"org.unixnu.xmetal"].fileSystemRepresentation);
            if (NSString *home = NSHomeDirectory(); home.length) {
                NSString *homeCaches = [[home stringByAppendingPathComponent:@"Library/Caches"]
                                        stringByAppendingPathComponent:@"org.unixnu.xmetal"];
                pushCandidate(homeCaches.fileSystemRepresentation);
            }
            if (NSString *tmp = NSTemporaryDirectory(); tmp.length) {
                NSString *tmpCache = [tmp stringByAppendingPathComponent:@"org.unixnu.xmetal"];
                pushCandidate(tmpCache.fileSystemRepresentation);
            }
            for (const auto &cand : candidates) {
                if (probeWritableCacheDir(cand, 0700)) {
                    paths.primary = cand;
                    break;
                }
            }
        }
        for (const auto &d : defaults) addFallback(d);
        if (paths.primary.empty() && !extras.empty()) paths.primary = extras[0];
        paths.fallbacks = std::move(extras);
    });
    return paths;
}
#endif

}

#include "xMetalConstantValues.inc"

namespace {
struct CatalogStorage {
    std::shared_ptr<air::Library> catalog;
    NSDictionary<NSString *, NSNumber *> *stages;
    NSArray<NSString *> *names;
    NSArray<NSString *> *externNames;
    std::map<std::string, const air::Entry *> bitcodeMap;
    struct Signature {
        std::mutex build;
        air::FunctionInfo info;
        uint32_t threadLimit=0;
    };
    std::map<std::string,Signature> signatures;
    std::mutex table;

    FunctionSpecializations specs;

    bool specialize(const std::string &key, const air::ConstantAssignments &bindings,
                    air::SpecializedFunction &out, std::string *reasonOut = nullptr)
    {
        profiles::Request request;
        auto lower = [&](air::SpecializedFunction &value, std::string &reason) {
            request.ran=true;
            return catalog->specialize(key, bindings, value, reason);
        };
        NativeBuildTiming *timer=nullptr;
#if TARGET_OS_IOS && defined(XMETAL_DRIVER_BUNDLE)
        static const bool trace = isBackboardd();
        NativeBuildTiming timing;
        if (trace) timer=&timing;
#endif
        const bool ok = specs.get(key, bindings, out, reasonOut, lower, timer);
        request.finish(profiles::Group::Function, true, ok);
        if (ok && request.ran) profiles::capture([&] {
            return profiles::encode(*catalog, key, profiles::Op::Function, out.bindings);
        });
#if TARGET_OS_IOS && defined(XMETAL_DRIVER_BUNDLE)
        if (trace && timing.slow()) {
            static SlowCompileReports reports;
            if (reports.take())
                os_log(OS_LOG_DEFAULT,
                    "xMetal slow specialization result=%{public}s key_wait_us=%{public}lld frontend_us=%{public}lld",
                    !ok ? "failed" : timing.ran ? "validated" : "memory",
                    (long long)timing.wait.count(), (long long)timing.work.count());
        }
#endif
        return ok;
    }

    // Published entries are immutable and std::map keeps their addresses stable.
    const Signature *signature(const std::string &key, std::string *reasonOut = nullptr)
    {
        Signature *slot;
        {
            std::lock_guard<std::mutex> guard(table);
            slot = &signatures[key];
        }
        std::lock_guard<std::mutex> guard(slot->build);
        if (slot->info.stage == air::Stage::Invalid) {
            std::string reason;
            if (!catalog->reflectWithThreadLimit(key,slot->info,slot->threadLimit,reason)) {
                if (reasonOut) *reasonOut = std::move(reason);
                return nullptr;
            }
        }
        return slot;
    }

    bool reflect(const std::string &key, air::FunctionInfo &out, std::string *reasonOut = nullptr)
    {
        const auto *slot=signature(key,reasonOut);
        if (!slot) return false;
        out = slot->info;
        return true;
    }
};

struct CatalogPoolKey {
    size_t length = 0;
    uint64_t h0 = 0;
    uint64_t h1 = 0;
    bool operator<(const CatalogPoolKey &o) const {
        if (length != o.length) return length < o.length;
        if (h0 != o.h0) return h0 < o.h0;
        return h1 < o.h1;
    }
};

CatalogPoolKey makeCatalogPoolKey(const uint8_t *data, size_t length)
{
    auto mix = [](uint64_t x) -> uint64_t {
        x ^= x >> 30;
        x *= 0xbf58476d1ce4e5b9ull;
        x ^= x >> 27;
        x *= 0x94d049bb133111ebull;
        return x ^ (x >> 31);
    };
    uint64_t h0 = 0x243f6a8885a308d3ull ^ uint64_t(length);
    uint64_t h1 = 0x13198a2e03707344ull ^ (uint64_t(length) * 0x9e3779b97f4a7c15ull);
    auto absorb = [&](size_t off, size_t len) {
        if (!data || off >= length) return;
        const size_t n = std::min(len, length - off);
        const uint8_t *p = data + off;
        size_t i = 0;
        for (; i + 8 <= n; i += 8) {
            uint64_t w = 0;
            std::memcpy(&w, p + i, 8);
            h0 = mix(h0 ^ w);
            h1 = mix(h1 ^ (w + 0x9e3779b97f4a7c15ull + off + i));
        }
        if (i < n) {
            uint64_t tail = 0;
            std::memcpy(&tail, p + i, n - i);
            h0 = mix(h0 ^ tail);
            h1 = mix(h1 ^ (tail + n - i));
        }
    };
    if (length <= 4096) {
        absorb(0, length);
    } else {
        absorb(0, 512);
        absorb(length - 512, 512);
        constexpr size_t samples = 16;
        const size_t span = length - 1024;
        for (size_t s = 0; s < samples; ++s) {
            const size_t off = 512 + (span * s) / samples;
            absorb(off, 64);
        }
    }
    return {length, h0, h1};
}

struct CatalogPoolSlot {
    std::mutex build;
    std::vector<std::weak_ptr<CatalogStorage>> live;
};
}

@interface xMetalCatalogPool : NSObject {
@public
    std::map<CatalogPoolKey, std::shared_ptr<CatalogPoolSlot>> slots;
}
@end
@implementation xMetalCatalogPool
@end

@interface xMetalLibrary ()
- (xMetalFunction *)newFunctionWithName:(NSString *)name constantValues:(MTLFunctionConstantValues *)values
                        specializedName:(NSString *)alias error:(NSError **)error;
- (xMetalFunction *)newFunctionWithName:(NSString *)name constantValues:(MTLFunctionConstantValues *)values
                        specializedName:(NSString *)alias logFailure:(BOOL)logFailure error:(NSError **)error;
- (const air::Library *)catalog;
- (CatalogStorage *)storage;
- (FunctionVariants *)variants;
- (instancetype)initWithDevice:(xMetalDevice *)device bytes:(const uint8_t *)bytes
                        length:(size_t)length snapshot:(std::vector<uint8_t>)snapshot error:(NSError **)error;
@end

@interface xMetalFunction ()
@property(nonatomic, readonly, copy) NSString *entryName;
@property(nonatomic, readonly) xMetalLibrary *library;
@property(nonatomic, readwrite) MTLFunctionOptions options;
- (std::shared_ptr<const xMetalFunctionVariant>)variantRef;
- (instancetype)initWithLibrary:(xMetalLibrary *)library name:(NSString *)name type:(MTLFunctionType)type
                       bindings:(const air::ConstantAssignments *)bindings specializedName:(NSString *)alias
                         reason:(std::string *)reasonOut;
@end

@interface xMetalComputePipelineState ()
#if !defined(XMETAL_DRIVER_BUNDLE)
@property(nonatomic, readwrite, copy) NSString *label;
#endif
@property(nonatomic, readonly) BOOL usesStageInput;
@property(nonatomic, readonly) BOOL isIndirectCompute;
@property(nonatomic, readonly) BOOL isGeneralCompute;
@property(nonatomic) BOOL supportIndirectCommandBuffers;
- (BOOL)pinPrograms:(BorrowedResources::Programs &)programs;
- (instancetype)initWithFunction:(xMetalFunction *)function scanoutKind:(uint8_t)kind
                     stageInputs:(const air::ComputeStageInputs &)inputs error:(NSError **)error;
- (const air::ComputeStageInputs &)generalStageInputs;
- (const air::Shader *)program;
- (const air::Shader *)programForStorage:(air::TextureFormat)format;
- (const air::IndirectComputeLayout *)indirectTemplate;
- (const air::GeneralComputeLayout *)generalTemplate;
- (BOOL)configureGeneralLinks:(MTLLinkedFunctions *)linked;
- (NSUInteger)declaredKernelThreadLimit;
- (BOOL)visibleTableAtIndex:(unsigned)index;
- (BOOL)enableGeneralFallback;
- (BOOL)configureIndirectMaxThreads:(NSUInteger)requestedMax required:(MTLSize)required
                    multipleOfWidth:(BOOL)multipleOfWidth;
- (BOOL)configureGeneralMaxThreads:(NSUInteger)requestedMax required:(MTLSize)required
                   multipleOfWidth:(BOOL)multipleOfWidth;
- (LiveProgram)indirectVariantForLocalSize:(std::array<uint32_t, 3>)localSize
                            storageFormats:(const std::vector<air::TextureFormat> &)formats
                                    status:(IOReturn *)statusOut;
- (LiveProgram)generalVariantForLocalSize:(std::array<uint32_t, 3>)localSize
                           storageFormats:(const std::array<air::TextureFormat, 128> &)imageFormats
                         threadgroupBytes:(const std::array<uint32_t, 31> &)tgBytes
                           nonUniformGrid:(BOOL)nonUniform
                                   status:(IOReturn *)statusOut;
- (LiveProgram)generalVariantForLocalSize:(std::array<uint32_t, 3>)localSize
                           storageFormats:(const std::array<air::TextureFormat, 128> &)imageFormats
                         threadgroupBytes:(const std::array<uint32_t, 31> &)tgBytes
                           nonUniformGrid:(BOOL)nonUniform
                                   layout:(const air::GeneralComputeLayout &)layout
                                   status:(IOReturn *)statusOut;
@end

@implementation xMetalDevice (NativeLibrary)
- (MTLSize)maxThreadsPerThreadgroup
{
    const auto limits = computeLimits(self);
    return MTLSizeMake(limits.x, limits.y, limits.z);
}
- (NSUInteger)maxThreadgroupMemoryLength
{
    return computeLimits(self).sharedBytes;
}
- (NSUInteger)maxTotalComputeThreadsPerThreadgroup
{
    return computeLimits(self).total;
}
- (xMetalLibrary *)newLibraryWithData:(dispatch_data_t)data error:(NSError **)error
{
    if (error) *error = nil;
    lt::note(lt::Stage::Data);
    if (self.chipID != XMETAL_A840_CHIP_ID) {
        lt::note(lt::Stage::DataInvalid);
        fail(error, MTLLibraryErrorUnsupported, @"xMetal requires Adreno 840");
        return nil;
    }
    if (!data || dispatch_data_get_size(data) < 88 || dispatch_data_get_size(data) > std::vector<uint8_t>().max_size()) {
        lt::note(lt::Stage::DataInvalid);
        fail(error, MTLLibraryErrorCompileFailure, @"Invalid Metal library length");
        return nil;
    }
    const void *bytes = nullptr;
    size_t length = 0;
    __attribute__((objc_precise_lifetime)) dispatch_data_t map = dispatch_data_create_map(data, &bytes, &length);
    if (!map || !bytes || length != dispatch_data_get_size(data)) {
        lt::note(lt::Stage::MappingFailed);
        fail(error, MTLLibraryErrorInternal, @"Could not map the complete Metal library");
        return nil;
    }
    try {
        return [[xMetalLibrary alloc] initWithDevice:self bytes:static_cast<const uint8_t *>(bytes)
                                              length:length snapshot:{} error:error];
    } catch (const std::bad_alloc &) {
        lt::note(lt::Stage::CatalogInvalid);
        fail(error, MTLLibraryErrorInternal, @"Could not allocate the Metal function index");
        return nil;
    }
}

- (xMetalComputePipelineState *)newComputePipelineStateWithFunction:(xMetalFunction *)function error:(NSError **)error
{
    if (object_getClass(function)==xMetalFunction.class && function.stageInputAttributes.count) {
        NSError *localErr = nil;
        fail(&localErr,MTLLibraryErrorUnsupported,@"Compute attributes require a stage input descriptor");
        logComputePSONil(function, localErr, "stage-input-attributes");
        if (error) *error = localErr;
        return nil;
    }
    return [self newComputeState:function stageInputs:air::ComputeStageInputs{} error:error];
}
- (xMetalComputePipelineState *)newComputeState:(xMetalFunction *)function
                                   stageInputs:(const air::ComputeStageInputs &)inputs error:(NSError **)error
{
    if (error) *error = nil;
    if (![function isMemberOfClass:xMetalFunction.class] || function.device != self ||
        function.functionType != MTLFunctionTypeKernel) {
        NSError *localErr = nil;
        fail(&localErr, MTLLibraryErrorUnsupported, @"A compute function from this device is required");
        logComputePSONil(function, localErr, "invalid-function");
        if (error) *error = localErr;
        return nil;
    }
    if (!computeLimits(self).x) {
        NSError *localErr = nil;
        fail(&localErr, MTLLibraryErrorUnsupported, @"Compute is unavailable on this accelerator configuration");
        logComputePSONil(function, localErr, "compute-unavailable");
        if (error) *error = localErr;
        return nil;
    }
    if (function.functionConstantsDictionary.count) {
        NSError *localErr = nil;
        fail(&localErr, MTLLibraryErrorUnsupported, @"Function specialization required");
        logComputePSONil(function, localErr, "unspecialized-constants");
        if (error) *error = localErr;
        return nil;
    }
    NSError *localErr = nil;
    auto *state = [[xMetalComputePipelineState alloc] initWithFunction:function scanoutKind:0
                                                          stageInputs:inputs error:&localErr];
    if (!state) logComputePSONil(function, localErr, nullptr);
    if (error) *error = localErr;
    return state;
}
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithMeshDescriptor:(MTLMeshRenderPipelineDescriptor *)descriptor
                                                              options:(MTLPipelineOption)options
                                                           reflection:(MTLAutoreleasedRenderPipelineReflection *)reflection
                                                                error:(NSError **)error
{
    if (reflection) *reflection=nil;
    if (error) *error=nil;
    if (object_getClass(descriptor)!=object_getClass([MTLMeshRenderPipelineDescriptor new])) {
        fail(error,MTLLibraryErrorUnsupported,@"Unsupported mesh pipeline descriptor or options");
        return nil;
    }
    MTLMeshRenderPipelineDescriptor *p=[descriptor copy];
    if (!xMetalCanCompile(options,p.binaryArchives,error)) return nil;
    auto state=[[xMetalRenderPipelineState alloc] initWithMesh:p device:self error:error];
    if (state && reflection && options) {
        *reflection=xMetalRenderReflection(nil,(id)p.fragmentFunction,nil,(id)p.objectFunction,(id)p.meshFunction,options,error);
        if (!*reflection) return nil;
    }
    return (id)state;
}
- (void)newRenderPipelineStateWithMeshDescriptor:(MTLMeshRenderPipelineDescriptor *)descriptor
                                        options:(MTLPipelineOption)options
                              completionHandler:(MTLNewRenderPipelineStateWithReflectionCompletionHandler)completion
{
    if (!completion) return;
    MTLMeshRenderPipelineDescriptor *snapshot=[descriptor copy];
    xMetalCompileAsync(^dispatch_block_t {
        NSError *error=nil;
        MTLRenderPipelineReflection *reflection=nil;
        auto state=[self newRenderPipelineStateWithMeshDescriptor:snapshot options:options
                                                      reflection:&reflection error:&error];
        return ^{ completion(state,reflection,error); };
    });
}
@end

@implementation xMetalLibrary {
    std::shared_ptr<CatalogStorage> _storage;
    FunctionVariants _variants;
    NativePrograms _compiled;
#if defined(XMETAL_DRIVER_BUNDLE)
    id<MTLLibrary> _compilerReflection;
#endif
}
#if defined(XMETAL_DRIVER_BUNDLE)
- (void)attachCompilerReflection:(id<MTLLibrary>)source
{
    if (source.device == (id)_device && [source respondsToSelector:@selector(reflectionForFunctionWithName:)])
        _compilerReflection = source;
}
#endif
- (MTLFunctionReflection *)reflectionForFunctionWithName:(NSString *)name
{
    if (![name isKindOfClass:NSString.class] || !_storage->stages[name]) return nil;
#if defined(XMETAL_DRIVER_BUNDLE)
    if (auto info=[_compilerReflection reflectionForFunctionWithName:name]) return info;
#endif
    return xMetalFunctionInfo([self newFunctionWithName:name]);
}
- (id<MTLFunction>)newIntersectionFunctionWithDescriptor:(MTLIntersectionFunctionDescriptor *)descriptor
                                                  error:(NSError **)error
{
    if (error) *error=nil;
    if ([descriptor isKindOfClass:MTLIntersectionFunctionDescriptor.class] && !descriptor.options &&
        xMetalValidArchives(self.device,descriptor.binaryArchives) &&
        [descriptor.name isKindOfClass:NSString.class] && descriptor.name.length &&
        (!descriptor.specializedName || ([descriptor.specializedName isKindOfClass:NSString.class] &&
                                         descriptor.specializedName.length))) {
        auto f=[self newFunctionWithName:descriptor.name specializedName:descriptor.specializedName];
        if (f && f.functionType==MTLFunctionTypeIntersection && !f.functionConstantsDictionary.count) return (id)f;
    }
    fail(error, MTLLibraryErrorUnsupported, @"Expected an unspecialized intersection function");
    return nil;
}
- (void)newIntersectionFunctionWithDescriptor:(MTLIntersectionFunctionDescriptor *)descriptor
                           completionHandler:(void (^)(id<MTLFunction>, NSError *))handler
{
    if (!handler) [NSException raise:NSInvalidArgumentException format:@"Missing intersection completion"];
    descriptor=[descriptor copy];
    xMetalCompileAsync(^dispatch_block_t {
        NSError *error = nil;
        id function = [self newIntersectionFunctionWithDescriptor:descriptor error:&error];
        return ^{ handler(function,error); };
    });
}
- (NativePrograms *)nativePrograms { return &_compiled; }
- (const air::Library *)catalog { return _storage->catalog.get(); }
- (CatalogStorage *)storage { return _storage.get(); }
- (FunctionVariants *)variants { return &_variants; }
- (NSArray<NSString *> *)functionNames { return _storage->names; }
- (NSArray<NSString *> *)externFunctionNames { return _storage->externNames; }
- (instancetype)initWithDevice:(xMetalDevice *)device snapshot:(std::vector<uint8_t>)bytes
                         error:(NSError **)error
{
    return [self initWithDevice:device bytes:nullptr length:0 snapshot:std::move(bytes) error:error];
}

- (instancetype)initWithDevice:(xMetalDevice *)device bytes:(const uint8_t *)bytes
                        length:(size_t)length snapshot:(std::vector<uint8_t>)snapshot error:(NSError **)error
{
    static char key;
    xMetalCatalogPool *pool;
    @synchronized (device) {
        pool = objc_getAssociatedObject(device,&key);
        if (!pool) {
            pool = [xMetalCatalogPool new];
            objc_setAssociatedObject(device,&key,pool,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    air::LibrarySlice slice{};
    const uint8_t *archivePtr = snapshot.data();
    size_t archiveLen = snapshot.size();
    if (bytes) {
        if (!air::selectLibrary(bytes,length,length,slice)) {
            lt::note(lt::Stage::ContainerRejected);
            fail(error, MTLLibraryErrorCompileFailure, @"Invalid or ambiguous Metal library container");
            return nil;
        }
        archivePtr = bytes + slice.offset;
        archiveLen = slice.size;
    }
    lt::container(archivePtr, archiveLen);
    const CatalogPoolKey poolKey = makeCatalogPoolKey(archivePtr, archiveLen);
    std::shared_ptr<CatalogPoolSlot> slot;
    @synchronized (pool) {
        for (auto it = pool->slots.begin(); it != pool->slots.end();) {
            bool eraseSlot = false;
            if (it->second.use_count() == 1) {
                std::unique_lock<std::mutex> lk(it->second->build, std::try_to_lock);
                if (lk.owns_lock()) {
                    auto &vec = it->second->live;
                    vec.erase(std::remove_if(vec.begin(), vec.end(),
                              [](const auto &w) { return w.expired(); }), vec.end());
                    eraseSlot = vec.empty();
                }
            }
            if (eraseSlot) it = pool->slots.erase(it);
            else ++it;
        }
        auto &entry = pool->slots[poolKey];
        if (!entry) entry = std::make_shared<CatalogPoolSlot>();
        slot = entry;
    }
    std::lock_guard<std::mutex> buildGuard(slot->build);
    slot->live.erase(std::remove_if(slot->live.begin(), slot->live.end(),
                     [](const auto &w) { return w.expired(); }), slot->live.end());
    // dispatch_data_create_map keeps the caller's immutable bytes live here.
    // Compare the complete AIR slice before allocating an owned copy on a miss.
    for (const auto &weak : slot->live) {
        auto item = weak.lock();
        if (item && item->catalog->archiveBytes() == archiveLen &&
            !std::memcmp(item->catalog->archiveData(), archivePtr, archiveLen)) {
            if ((self = [super init])) {
                _device = device;
                _storage = std::move(item);
                lt::note(lt::Stage::Hit);
            }
            return self;
        }
    }
    std::string detail;
    if (bytes) snapshot.assign(archivePtr, archivePtr + archiveLen);
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_LIBRARY_TRACE_TEST)
    const auto format = adoptFormat(archivePtr, archiveLen);
    air::LibraryFailure failure;
    auto catalog = air::Library::adopt(std::move(snapshot), detail, failure);
#else
    auto catalog = air::Library::adopt(std::move(snapshot), detail);
#endif
    if (!catalog) {
        lt::note(lt::Stage::AdoptFailed);
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_LIBRARY_TRACE_TEST)
        noteAdoptFailure(bytes != nullptr, format, failure);
#endif
        NSString *reason = [NSString stringWithUTF8String:detail.c_str()];
        fail(error, MTLLibraryErrorCompileFailure, reason.length ? reason : @"Invalid Metal library");
        return nil;
    }
    self = [self initWithDevice:device catalog:std::move(catalog) error:error];
    if (self) {
        slot->live.emplace_back(_storage);
        lt::note(lt::Stage::Fresh);
    } else {
        lt::note(lt::Stage::CatalogInvalid);
    }
    return self;
}

- (instancetype)initWithDevice:(xMetalDevice *)device catalog:(std::unique_ptr<air::Library>)catalog
                          error:(NSError **)error
{
    self = [super init];
    if (!self) return nil;
    if (!device || !catalog) {
        fail(error, MTLLibraryErrorCompileFailure, @"Missing Metal library catalog");
        return nil;
    }
#if TARGET_OS_IOS
    const auto &cachePaths = resolvedStageCachePaths();
    if (!cachePaths.primary.empty())
        catalog->enableGraphicsCache(cachePaths.primary.c_str(), cachePaths.fallbacks);
#endif
    const auto count = catalog->entries().size();
    NSMutableDictionary *stages = [NSMutableDictionary dictionaryWithCapacity:count];
    NSMutableArray *names = [NSMutableArray arrayWithCapacity:count];
    NSMutableArray *externNames = [NSMutableArray array];
    for (const auto &entry : catalog->entries()) {
        NSString *name = [[NSString alloc] initWithBytes:entry.name.data() length:entry.name.size()
                                                encoding:NSUTF8StringEncoding];
        if (!name.length || stages[name] || !entry.size) {
            fail(error, MTLLibraryErrorUnsupported, @"Ambiguous symbol or unsupported shader version");
            return nil;
        }
        if (isExternStage(entry.stage)) {
            stages[name] = @(MTLFunctionType(4));
            [externNames addObject:name];
            continue;
        }
        MTLFunctionType type;
        switch (entry.stage) {
            case air::Stage::Kernel: type = MTLFunctionTypeKernel; break;
            case air::Stage::Vertex: type = MTLFunctionTypeVertex; break;
            case air::Stage::Fragment: type = MTLFunctionTypeFragment; break;
            case air::Stage::Visible: type = MTLFunctionTypeVisible; break;
            case air::Stage::Intersection: type = MTLFunctionTypeIntersection; break;
            case air::Stage::Mesh: type = MTLFunctionTypeMesh; break;
            case air::Stage::Object: type = MTLFunctionTypeObject; break;
            default:
                fail(error, MTLLibraryErrorUnsupported, @"Unsupported function type in Metal library");
                return nil;
        }
        stages[name] = @(type);
        [names addObject:name];
    }
    _device = device;
    _storage = std::make_shared<CatalogStorage>();
    _storage->catalog = std::move(catalog);
    for (const auto &entry : _storage->catalog->entries())
        _storage->bitcodeMap.emplace(entry.name, &entry);
    _storage->names = [names copy];
    _storage->externNames = [externNames copy];
    _storage->stages = [stages copy];
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_LIBRARY_TRACE_TEST)
    if (count && _storage->catalog->entries().front().target == air::Entry::Target::IOS9)
        lt::note(lt::Stage::LegacyReady);
#endif
#if defined(XMETAL_DRIVER_BUNDLE)
    // Report successful legacy loads even when the player warms its
    // pipelines before the first video plane arrives. No paths or symbols.
    if (count && _storage->catalog->entries().front().target == air::Entry::Target::IOS9) {
        static std::atomic<unsigned> loads{0};
        if (loads.fetch_add(1, std::memory_order_relaxed) < 4)
            os_log(OS_LOG_DEFAULT, "xMetal MTLB 2.2 ready entries=%{public}zu bytes=%{public}zu",
                   count, _storage->catalog->archiveBytes());
    }
#endif
    return self;
}
- (xMetalFunction *)newFunctionWithName:(NSString *)name specializedName:(NSString *)alias reason:(std::string *)reasonOut
{
    if (![name isKindOfClass:NSString.class]) {
        lt::note(lt::Stage::NameInvalid);
        return nil;
    }
    NSString *key = [name copy];
    if (!key.length) {
        lt::note(lt::Stage::NameInvalid);
        return nil;
    }
    NSNumber *type = _storage->stages[key];
    if (!type) {
        lt::note(lt::Stage::MissingFunction);
        return nil;
    }
    const auto stage = MTLFunctionType(type.unsignedIntegerValue);
    auto result = [[xMetalFunction alloc] initWithLibrary:self name:key type:stage
                                        bindings:nullptr specializedName:alias reason:reasonOut];
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_LIBRARY_TRACE_TEST)
    const auto &entries = _storage->catalog->entries();
    const bool legacy = !entries.empty() && entries.front().target == air::Entry::Target::IOS9;
    lt::note(!result ? lt::Stage::FunctionFailed :
             stage == MTLFunctionTypeVertex ? (legacy ? lt::Stage::LegacyVertex : lt::Stage::Vertex) :
             stage == MTLFunctionTypeFragment ? (legacy ? lt::Stage::LegacyFragment : lt::Stage::Fragment) :
             lt::Stage::OtherStage);
#endif
    return result;
}
- (xMetalFunction *)newFunctionWithName:(NSString *)name specializedName:(NSString *)alias
{
    return [self newFunctionWithName:name specializedName:alias reason:nullptr];
}
- (xMetalFunction *)newFunctionWithName:(NSString *)name
{
    return [self newFunctionWithName:name specializedName:nil reason:nullptr];
}
- (xMetalFunction *)newFunctionWithName:(NSString *)name
                         constantValues:(MTLFunctionConstantValues *)values error:(NSError **)error
{
    return [self newFunctionWithName:name constantValues:values specializedName:nil logFailure:YES error:error];
}
- (xMetalFunction *)newFunctionWithName:(NSString *)name constantValues:(MTLFunctionConstantValues *)values
                        specializedName:(NSString *)alias error:(NSError **)error
{
    return [self newFunctionWithName:name constantValues:values specializedName:alias logFailure:YES error:error];
}
- (xMetalFunction *)newFunctionWithName:(NSString *)name constantValues:(MTLFunctionConstantValues *)values
                        specializedName:(NSString *)alias logFailure:(BOOL)logFailure error:(NSError **)error
{
    if (error) *error = nil;
    auto failAndLog = [&](const char *stage, MTLLibraryError code, NSString *message,
                          size_t count, const std::string &detail) -> xMetalFunction * {
        lt::note(lt::Stage::SpecializeFailed);
        NSError *localErr = nil;
        fail(&localErr, code, message);
        if (logFailure) {
            logSpecializeNil(stage, name, count, localErr,
                             !detail.empty() ? detail.c_str() : message.UTF8String);
        }
        if (error) *error = localErr;
        return nil;
    };
    const bool explicitValues = object_getClass(values) == xMetalFunctionConstantValues.class;
    if (!values || (!explicitValues && object_getClass(values) != object_getClass([MTLFunctionConstantValues new]))) {
        return failAndLog("values", MTLLibraryErrorUnsupported, @"Expected Metal function constant values", 0, {});
    }
    if (![name isKindOfClass:NSString.class] || !name.length ||
        (alias && (![alias isKindOfClass:NSString.class] || !alias.length))) {
        return failAndLog("name", MTLLibraryErrorUnsupported, @"Expected Metal function name", 0, {});
    }
    NSString *key = [name copy];
    NSNumber *typeNum = _storage->stages[key];
    if (!typeNum) {
        return failAndLog("not-found", MTLLibraryErrorFunctionNotFound, @"Function was not found in library", 0, {});
    }
    const auto fnType = MTLFunctionType(typeNum.unsignedIntegerValue);
    std::string reflectReason;
    air::FunctionInfo reflected;
    bool hasConstants = false;
    const char *keyUtf = key.UTF8String;
    if (fnType != MTLFunctionType(4)) {
        if (!keyUtf || !_storage->reflect(keyUtf, reflected, &reflectReason)) {
            return failAndLog("reflect", MTLLibraryErrorUnsupported, @"Unsupported function reflection", 0, reflectReason);
        }
        hasConstants = !reflected.constants.empty();
    } else if (keyUtf && _storage->reflect(keyUtf, reflected, &reflectReason)) {
        hasConstants = !reflected.constants.empty();
    } else {
        auto function = [self newFunctionWithName:key specializedName:alias reason:&reflectReason];
        if (!function) {
            return failAndLog("reflect", MTLLibraryErrorUnsupported, @"Unsupported function reflection", 0, reflectReason);
        }
        if (!function.functionConstantsDictionary.count) return function;
        hasConstants = true;
    }
    if (!hasConstants) {
        auto function = [self newFunctionWithName:key specializedName:alias reason:&reflectReason];
        if (!function) {
            return failAndLog("reflect", MTLLibraryErrorUnsupported, @"Unsupported function reflection", 0, reflectReason);
        }
        return function;
    }
    air::ConstantAssignments snapshot;
    if (!snapshotConstants(values, snapshot)) {
        return failAndLog("constants", MTLLibraryErrorUnsupported, @"Unsupported Metal constant values", 0, {});
    }
    std::string specReason;
    auto *variant = [[xMetalFunction alloc] initWithLibrary:self name:key
                                                      type:fnType bindings:&snapshot
                                           specializedName:alias reason:&specReason];
    if (!variant) {
        return failAndLog("specialize", MTLLibraryErrorCompileFailure,
                          @"Invalid or unsupported specialization", snapshot.size(), specReason);
    }
    lt::note(lt::Stage::SpecializeReady);
    return variant;
}
@end

// The SDK exposes only getters on these two classes. Use immutable
// subclasses over the independently verified AIR and MTLB data.
@interface xMetalVertexAttribute : MTLVertexAttribute
- (instancetype)initWithName:(NSString *)name attribute:(const air::FunctionAttribute &)a;
@end
@implementation xMetalVertexAttribute {
    NSString *_inputName;
    NSUInteger _inputSlot;
    MTLDataType _inputType;
    BOOL _isUsed, _controlPoint, _patchData;
}
- (instancetype)initWithName:(NSString *)name attribute:(const air::FunctionAttribute &)a
{
    if ((self = [super init])) {
        _inputName = [name copy];
        _inputSlot = a.slot;
        _isUsed = a.active;
        _controlPoint = a.patchControlPoint;
        _patchData = a.patchData;
        switch (a.type) {
        case air::AttributeType::Float: _inputType = MTLDataTypeFloat; break;
        case air::AttributeType::Float2: _inputType = MTLDataTypeFloat2; break;
        case air::AttributeType::Float3: _inputType = MTLDataTypeFloat3; break;
        case air::AttributeType::Float4: _inputType = MTLDataTypeFloat4; break;
        case air::AttributeType::Half: _inputType = MTLDataTypeHalf; break;
        case air::AttributeType::Half2: _inputType = MTLDataTypeHalf2; break;
        case air::AttributeType::Half3: _inputType = MTLDataTypeHalf3; break;
        case air::AttributeType::Half4: _inputType = MTLDataTypeHalf4; break;
        case air::AttributeType::Int: _inputType = MTLDataTypeInt; break;
        case air::AttributeType::Int2: _inputType = MTLDataTypeInt2; break;
        case air::AttributeType::Int3: _inputType = MTLDataTypeInt3; break;
        case air::AttributeType::Int4: _inputType = MTLDataTypeInt4; break;
        case air::AttributeType::UInt: _inputType = MTLDataTypeUInt; break;
        case air::AttributeType::UInt2: _inputType = MTLDataTypeUInt2; break;
        case air::AttributeType::UInt3: _inputType = MTLDataTypeUInt3; break;
        case air::AttributeType::UInt4: _inputType = MTLDataTypeUInt4; break;
        case air::AttributeType::Short: _inputType = MTLDataTypeShort; break;
        case air::AttributeType::Short2: _inputType = MTLDataTypeShort2; break;
        case air::AttributeType::Short3: _inputType = MTLDataTypeShort3; break;
        case air::AttributeType::Short4: _inputType = MTLDataTypeShort4; break;
        case air::AttributeType::UShort: _inputType = MTLDataTypeUShort; break;
        case air::AttributeType::UShort2: _inputType = MTLDataTypeUShort2; break;
        case air::AttributeType::UShort3: _inputType = MTLDataTypeUShort3; break;
        case air::AttributeType::UShort4: _inputType = MTLDataTypeUShort4; break;
        case air::AttributeType::Char: _inputType = MTLDataTypeChar; break;
        case air::AttributeType::Char2: _inputType = MTLDataTypeChar2; break;
        case air::AttributeType::Char3: _inputType = MTLDataTypeChar3; break;
        case air::AttributeType::Char4: _inputType = MTLDataTypeChar4; break;
        case air::AttributeType::UChar: _inputType = MTLDataTypeUChar; break;
        case air::AttributeType::UChar2: _inputType = MTLDataTypeUChar2; break;
        case air::AttributeType::UChar3: _inputType = MTLDataTypeUChar3; break;
        case air::AttributeType::UChar4: _inputType = MTLDataTypeUChar4; break;
        default: return nil;
        }
    }
    return self;
}
- (NSString *)name { return _inputName; }
- (NSUInteger)attributeIndex { return _inputSlot; }
- (MTLDataType)attributeType { return _inputType; }
- (BOOL)isActive { return _isUsed; }
- (BOOL)isPatchData { return _patchData; }
- (BOOL)isPatchControlPointData { return _controlPoint; }
@end

@interface xMetalStageAttribute : MTLAttribute
- (instancetype)initWithVertexAttribute:(MTLVertexAttribute *)attribute;
@end
@implementation xMetalStageAttribute {
    MTLVertexAttribute *_input;
}
- (instancetype)initWithVertexAttribute:(MTLVertexAttribute *)attribute
{
    if ((self = [super init])) _input = attribute;
    return self;
}
- (NSString *)name { return _input.name; }
- (NSUInteger)attributeIndex { return _input.attributeIndex; }
- (MTLDataType)attributeType { return _input.attributeType; }
- (BOOL)isActive { return _input.active; }
- (BOOL)isPatchData { return _input.patchData; }
- (BOOL)isPatchControlPointData { return _input.patchControlPointData; }
@end

@interface xMetalDeclaredConstant : MTLFunctionConstant
- (instancetype)initWithDeclaration:(const air::FunctionConstant &)entry;
@end
@implementation xMetalDeclaredConstant {
    NSString *_constantName;
    NSUInteger _constantIndex;
    MTLDataType _constantType;
    BOOL _constantRequired;
}
- (instancetype)initWithDeclaration:(const air::FunctionConstant &)entry
{
    if (!(self = [super init])) return nil;
    _constantName = [[NSString alloc] initWithBytes:entry.name.data() length:entry.name.size()
                                          encoding:NSUTF8StringEncoding];
    if (!_constantName.length) return nil;
    _constantIndex = entry.index;
    _constantRequired = entry.required;
    _constantType = constantDataType(entry.type);
    if (_constantType == MTLDataTypeNone) return nil;
    return self;
}
- (NSString *)name { return _constantName; }
- (NSUInteger)index { return _constantIndex; }
- (MTLDataType)type { return _constantType; }
- (BOOL)required { return _constantRequired; }
@end

#include "System/Arguments.inc"
#include "System/BindingReflection.inc"

#if (TARGET_OS_IOS && defined(XMETAL_DRIVER_BUNDLE)) || defined(XMETAL_TEST_FRAGMENT_PREFETCH)
static void reportPrefetch(bool ran,bool ok,const air::Library::CacheStats &delta)
{
    struct Counters { uint64_t jobs=0,skipped=0,ready=0,failed=0,hits=0,misses=0,published=0; };
    static std::mutex lock;
    static Counters counters;
    Counters c;
    {
        std::lock_guard<std::mutex> guard(lock);
        ++counters.jobs;
        counters.skipped+=!ran;
        counters.ready+=ran && ok;
        counters.failed+=ran && !ok;
        counters.hits+=delta.primaryHits+delta.fallbackHits;
        counters.misses+=delta.misses();
        counters.published+=delta.published;
        c=counters;
    }
#if defined(XMETAL_DRIVER_BUNDLE)
    if (!(c.jobs&(c.jobs-1)) || !(c.jobs%32))
        os_log(OS_LOG_DEFAULT,
            "XMWARM1 jobs=%{public}llu skipped=%{public}llu ready=%{public}llu failed=%{public}llu "
            "hits=%{public}llu misses=%{public}llu published=%{public}llu",
            c.jobs,c.skipped,c.ready,c.failed,c.hits,c.misses,c.published);
#else
    (void)c;
#endif
}

#if !defined(XMETAL_TEST_FRAGMENT_PREFETCH)
static
#endif
dispatch_queue_t fragmentQueue(unsigned lane)
{
    // Keep two serial lanes, so speculative work stays bounded even if
    // the caller creates many distinct specializations before any PSO.
    static dispatch_queue_t queues[2] = {
        dispatch_queue_create("org.unixnu.xmetal.fragment.0",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,QOS_CLASS_USER_INITIATED,0)),
        dispatch_queue_create("org.unixnu.xmetal.fragment.1",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,QOS_CLASS_USER_INITIATED,0))
    };
    return queues[lane & 1];
}

static std::shared_ptr<FragmentPrefetch> prepareFragment(
    xMetalLibrary *library, const std::string &name,
    const std::shared_ptr<const xMetalFunctionVariant> &variant)
{
    // Bound canceled-but-not-yet-drained operations separately from ready programs.
    static std::atomic<unsigned> queued{0};
    if (queued.load(std::memory_order_relaxed)>=FragmentPrefetch::limit) return {};
    bool enqueue=false;
    auto ticket=variant->programs.scheduleFragment(name,enqueue);
    if (!enqueue) return ticket;
    // The compositor often creates functions and pipelines serially.
    // A lone request must be eligible. If a pipeline arrives immediately
    // its normal lookup can still claim the ticket before the worker.
    // Capture the validated immutable function, not a descriptor or its
    // caller-owned values. No upload and no Metal callbacks on this queue.
    const std::string symbol=name;
    const auto held=variant;
    const auto chip=library.device.chipID;
    if (queued.fetch_add(1,std::memory_order_relaxed)>=FragmentPrefetch::limit) {
        queued.fetch_sub(1,std::memory_order_relaxed);
        return {};
    }
    static std::atomic<unsigned> lane{0};
    auto queue=fragmentQueue(lane.fetch_add(1,std::memory_order_relaxed));
    dispatch_async(queue, ^{
        @autoreleasepool {
            const auto before=air::Library::threadCacheStats();
            bool ran=false;
            LiveProgram program;
            try {
                program=held->programs.prefetchFragment(symbol,*ticket,[&](ProgramSet &built) {
                    ran=true;
                    std::string detail;
                    built.primary=library.catalog->compileBaseFragment(chip,symbol,held->bindings,built.controls,
                                                                       built.controlsAnalyzed,detail,false);
                    if (!built.controlsAnalyzed) built.controls.clear();
                    return bool(built.primary);
                });
            } catch (const std::exception &) {
                // No negative cache. The PSO path retries and reports errors normally.
            }
            const auto delta=air::Library::threadCacheStats()-before;
            if (ran && program) profiles::capture([&] {
                return profiles::encode(*library.catalog,symbol,profiles::Op::Graphics,held->bindings);
            });
            reportPrefetch(ran,bool(program),delta);
            queued.fetch_sub(1,std::memory_order_relaxed);
        }
    });
    return ticket;
}
#endif

@implementation xMetalFunction {
#if (TARGET_OS_IOS && defined(XMETAL_DRIVER_BUNDLE)) || defined(XMETAL_TEST_FRAGMENT_PREFETCH)
    std::shared_ptr<FragmentPrefetch> _fragmentPrefetch;
#endif
    std::shared_ptr<const xMetalFunctionVariant> _variant;
    std::vector<air::ArgumentField> _arguments;
    xMetalBitCodeHash _bitCodeHash;
    uint8_t _tessellation;
}
- (const xMetalFunctionVariant *)variant { return _variant.get(); }
- (std::shared_ptr<const xMetalFunctionVariant>)variantRef { return _variant; }
- (const xMetalBitCodeHash *)bitCodeHash { return &_bitCodeHash; }
#if defined(XMETAL_DRIVER_BUNDLE)
- (NSData *)xMetalDAGBitcodeWithHash:(uint8_t *)hashOut error:(NSError **)error
{
    if (!_variant) return [self xMetalAirBitcodeWithHash:hashOut];
    const auto *storage=_library.storage;
    if (!storage || !storage->catalog || !_entryName.length) return nil;
    const auto catalog=storage->catalog;
    auto values=[MTLFunctionConstantValues new];
    for (const auto &assignment:_variant->bindings) {
        const MTLDataType type=constantDataType(assignment.type);
        if (assignment.index==UINT32_MAX || type==MTLDataTypeNone) return nil;
        const auto words=assignment.words();
        [values setConstantValue:words.data() type:type atIndex:assignment.index];
    }
    auto descriptor=[MTLFunctionDescriptor functionDescriptor];
    // The DAG alias resolver still maps public names to the original symbol.
    descriptor.name=_entryName;
    descriptor.constantValues=values;
    dispatch_data_t archive=dispatch_data_create(catalog->archiveData(),catalog->archiveBytes(),nullptr,^{(void)catalog;});
    if (!archive) return nil;
    NSData *air = nil;
    @try {
        air = specializedStitchAir(self.device,class_getSuperclass(xMetalDevice.class),
                                   archive,descriptor,_functionType,error);
    } @catch (NSException *) {
        if (error) {
            *error = [NSError errorWithDomain:MTLLibraryErrorDomain code:MTLLibraryErrorUnsupported
                                     userInfo:@{NSLocalizedDescriptionKey: @"Native DAG specialization raised an exception"}];
        }
        return nil;
    }
    if (air && hashOut) CC_SHA256(air.bytes,CC_LONG(air.length),hashOut);
    return air;
}
#endif
- (NSData *)xMetalAirBitcodeWithHash:(uint8_t *)hashOut
{
    auto *storage = _library.storage;
    if (!storage || !_entryName.UTF8String) return nil;
    auto it = storage->bitcodeMap.find(_entryName.UTF8String);
    if (it == storage->bitcodeMap.end()) return nil;
    const auto &entry = *it->second;
    auto catalog = storage->catalog;
    const auto *base = catalog->archiveData();
    if (hashOut) std::memcpy(hashOut, base + entry.digestOffset, CC_SHA256_DIGEST_LENGTH);
    return [[NSData alloc] initWithBytesNoCopy:const_cast<uint8_t *>(base + entry.wrappedOffset())
                                        length:entry.wrappedSize()
                                   deallocator:^(void *, NSUInteger) { (void)catalog; }];
}
- (instancetype)initWithLibrary:(xMetalLibrary *)library name:(NSString *)name type:(MTLFunctionType)type
                       bindings:(const air::ConstantAssignments *)bindings specializedName:(NSString *)alias
                         reason:(std::string *)reasonOut
{
    if (!(self = [super init])) return nil;
    const char *key = name.UTF8String;
    if (!key || !library.catalog) return nil;
    const bool isExtern = (type == MTLFunctionType(4));
    try {
        air::FunctionInfo info;
        std::string reason;
        if (isExtern) {
            if (bindings) {
                air::SpecializedFunction result;
                if (!library.storage->specialize(key, *bindings, result, &reason)) {
                    if (reasonOut) *reasonOut = std::move(reason);
                    return nil;
                }
                info = std::move(result.signature);
                if (!isExternStage(info.stage) || !info.attributes.empty()) return nil;
                _variant = library.variants->get(key, result);
            } else if (library.storage->reflect(key, info, &reason)) {
                if (!isExternStage(info.stage) || !info.attributes.empty()) return nil;
            } else {
                const auto &entries = library.catalog->entries();
                const bool found = std::any_of(entries.begin(), entries.end(), [&](const air::Entry &e) {
                    return e.name == key && isExternStage(e.stage);
                });
                if (!found) {
                    if (reasonOut) *reasonOut = std::move(reason);
                    return nil;
                }
                info = {};
            }
        } else {
            if (bindings) {
                air::SpecializedFunction result;
                if (!library.storage->specialize(key, *bindings, result, &reason)) {
                    if (reasonOut) *reasonOut = std::move(reason);
                    return nil;
                }
                info = std::move(result.signature);
                _variant = library.variants->get(key, result);
            } else if (!library.storage->reflect(key, info, &reason)) {
                if (reasonOut) *reasonOut = std::move(reason);
                return nil;
            }
            const auto stage = type == MTLFunctionTypeVertex ? air::Stage::Vertex :
                               type == MTLFunctionTypeFragment ? air::Stage::Fragment :
                               type == MTLFunctionTypeMesh ? air::Stage::Mesh :
                               type == MTLFunctionTypeObject ? air::Stage::Object :
                               type == MTLFunctionTypeVisible ? air::Stage::Visible :
                               type == MTLFunctionTypeIntersection ? air::Stage::Intersection :
                               type == MTLFunctionTypeKernel ? air::Stage::Kernel : air::Stage::Invalid;
            if (stage == air::Stage::Invalid || stage != info.stage ||
                (stage != air::Stage::Vertex && stage != air::Stage::Kernel && !info.attributes.empty())) return nil;
        }
        if (type == MTLFunctionTypeVertex) {
            const auto &entries = library.catalog->entries();
            const auto it = std::find_if(entries.begin(), entries.end(),
                [&](const air::Entry &e) { return e.name == key; });
            if (it == entries.end()) return nil;
            _tessellation = it->tessellation;
        }
        _arguments=std::move(info.arguments);
        if (info.constants.empty()) {
            _functionConstantsDictionary = @{};
        } else {
            auto table = [NSMutableDictionary<NSString *, MTLFunctionConstant *>
                          dictionaryWithCapacity:info.constants.size()];
            for (const auto &entry : info.constants) {
                auto c = [[xMetalDeclaredConstant alloc] initWithDeclaration:entry];
                if (!c || table[c.name]) {
                    if (reasonOut) *reasonOut = "unsupported declared constant type";
                    return nil;
                }
                table[c.name] = c;
            }
            _functionConstantsDictionary = [table copy];
        }
        if (!info.attributes.empty()) {
            const auto count = info.attributes.size();
            auto vertices = [NSMutableArray<MTLVertexAttribute *> arrayWithCapacity:count];
            auto inputs = [NSMutableArray<MTLAttribute *> arrayWithCapacity:count];
            for (const auto &entry : info.attributes) {
                auto attributeName = [[NSString alloc] initWithBytes:entry.name.data() length:entry.name.size()
                                                              encoding:NSUTF8StringEncoding];
                if (!attributeName.length) return nil;
                auto a = [[xMetalVertexAttribute alloc] initWithName:attributeName attribute:entry];
                if (!a) return nil;
                auto b = [[xMetalStageAttribute alloc] initWithVertexAttribute:a];
                if (!b) return nil;
                [vertices addObject:a];
                [inputs addObject:b];
            }
            if (type == MTLFunctionTypeVertex) _vertexAttributes = [vertices copy];
            _stageInputAttributes = [inputs copy];
        }
    } catch (const std::bad_alloc &) {
        return nil;
    }
    _library = library;
    // A specialized name is presentation only. Code lookup and cache keys
    // always use the original, validated archive symbol.
    _entryName = [name copy];
    _name = alias ? [alias copy] : _entryName;
    _functionType = type;

    CC_SHA256_CTX hashCtx;
    CC_SHA256_Init(&hashCtx);
    const uint32_t fnType = uint32_t(type);
    CC_SHA256_Update(&hashCtx, &fnType, sizeof(fnType));
    const auto &bitcodeMap = library.storage->bitcodeMap;
    auto bitIt = bitcodeMap.find(key);
    if (bitIt != bitcodeMap.end()) {
        CC_SHA256_Update(&hashCtx, library.catalog->archiveData() + bitIt->second->digestOffset,
                         CC_SHA256_DIGEST_LENGTH);
    } else {
        const uintptr_t tag = reinterpret_cast<uintptr_t>(library.catalog);
        CC_SHA256_Update(&hashCtx, &tag, sizeof(tag));
    }
    CC_SHA256_Update(&hashCtx, key, CC_LONG(std::strlen(key)));
    const uint8_t sep = 0;
    CC_SHA256_Update(&hashCtx, &sep, 1);
    if (const char *aliasUtf = _name.UTF8String)
        CC_SHA256_Update(&hashCtx, aliasUtf, CC_LONG(std::strlen(aliasUtf)));
    if (_variant) {
        for (const auto &b : _variant->bindings) {
            const uint32_t words[6] = {b.index, uint32_t(b.type), b.bits, b.extra[0], b.extra[1], b.extra[2]};
            CC_SHA256_Update(&hashCtx, words, sizeof(words));
        }
    }
    CC_SHA256_Final(_bitCodeHash.key, &hashCtx);
#if (TARGET_OS_IOS && defined(XMETAL_DRIVER_BUNDLE)) || defined(XMETAL_TEST_FRAGMENT_PREFETCH)
    if (_variant && type==MTLFunctionTypeFragment && !_variant->bindings.empty()
#if TARGET_OS_IOS
        && isBackboardd()
#endif
    ) {
        try { _fragmentPrefetch=prepareFragment(library,key,_variant); }
        catch (const std::exception &) { /* Optional prefetch. */ }
    }
#endif
    return self;
}
- (xMetalDevice *)device { return _library.device; }
- (MTLPatchType)patchType { return static_cast<MTLPatchType>(_tessellation & 3); }
- (NSInteger)patchControlPointCount { return _tessellation ? _tessellation >> 2 : -1; }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
- (id<MTLArgumentEncoder>)newArgumentEncoderWithBufferIndex:(NSUInteger)index
{
    return [self newArgumentEncoder:index reflection:nullptr];
}
- (id<MTLArgumentEncoder>)newArgumentEncoderWithBufferIndex:(NSUInteger)index
                                               reflection:(MTLAutoreleasedArgument *)reflection
{
    return [self newArgumentEncoder:index reflection:reflection];
}
- (id<MTLArgumentEncoder>)newArgumentEncoder:(NSUInteger)index reflection:(MTLAutoreleasedArgument *)reflection
{
    if (reflection) *reflection=nil;
    for (const auto &arg:_arguments) if (arg.index==index) {
        auto binding=[[xMetalBufferBinding alloc] initWithLayout:arg];
        auto result=[self.device newArgumentEncoderWithBufferBinding:binding];
        if (result && reflection) *reflection=[binding legacyArgument];
        return result;
    }
    return nil;
}
#pragma clang diagnostic pop
@end

id<MTLComputePipelineState> xmetal::scanout::encodedPipeline(id<MTLFunction> function)
{
    if (object_getClass(function) != xMetalFunction.class) return nil;
    auto *fn = (xMetalFunction *)function;
    if (fn.functionType != MTLFunctionTypeKernel || fn.stageInputAttributes.count ||
        fn.functionConstantsDictionary.count || fn.variant || !computeLimits(fn.device).x ||
        ![fn.entryName isEqualToString:@"scanout_encoded"]) return nil;
    return (id<MTLComputePipelineState>)[[xMetalComputePipelineState alloc]
        initWithFunction:fn scanoutKind:1 stageInputs:air::ComputeStageInputs{} error:nullptr];
}

id<MTLComputePipelineState> xmetal::scanout::stridedPipeline(id<MTLFunction> function)
{
    if (object_getClass(function) != xMetalFunction.class) return nil;
    auto *fn = (xMetalFunction *)function;
    if (fn.functionType != MTLFunctionTypeKernel || fn.stageInputAttributes.count ||
        fn.functionConstantsDictionary.count || !fn.variant || !computeLimits(fn.device).x ||
        (![fn.entryName isEqualToString:@"scanout_opaque_strided_vec4"] &&
         ![fn.entryName isEqualToString:@"scanout_opaque_strided_u32"])) return nil;
    return (id<MTLComputePipelineState>)[[xMetalComputePipelineState alloc]
        initWithFunction:fn scanoutKind:2 stageInputs:air::ComputeStageInputs{} error:nullptr];
}

@implementation xMetalComputePipelineState {
    uint64_t _traceID;
    uint32_t _declaredKernelThreadLimit;
    LiveProgram _programs;
    BOOL _indirectCompute;
    xMetalLibrary *_indirectLibrary;
    std::string _indirectEntry;
    std::shared_ptr<const xMetalFunctionVariant> _indirectVariant;
    air::IndirectComputeLayout _indirectTemplate;
    std::shared_ptr<IndirectVariantCache> _indirectCache;
    NSUInteger _indirectMaxThreads;
    MTLSize _indirectRequiredThreads;
    BOOL _generalCompute;
    BOOL _generalFallbackChecked;
    xMetalLibrary *_generalLibrary;
    std::string _generalEntry;
    std::shared_ptr<const xMetalFunctionVariant> _generalVariant;
    air::GeneralComputeLayout _generalTemplate;
    air::v2::VisibleLinks _generalLinks;
    uint32_t _visibleTableMask;
    NSArray *_linkOwners;
    air::ComputeStageInputs _generalStageInputs;
    std::shared_ptr<GeneralVariantCache> _generalCache;
    NSUInteger _generalMaxThreads;
    MTLSize _generalRequiredThreads;
}
- (const air::ComputeStageInputs &)generalStageInputs { return _generalStageInputs; }
- (instancetype)initWithFunction:(xMetalFunction *)function scanoutKind:(uint8_t)kind
                     stageInputs:(const air::ComputeStageInputs &)inputs error:(NSError **)error
{
    if (!function || !function.device) return nil;
#if defined(XMETAL_DRIVER_BUNDLE)
    self = [super initWithDevice:function.device pipelineStateDescriptor:[MTLComputePipelineDescriptor new]];
#else
    self = [super init];
#endif
    if (!self) return nil;
    _traceID = xMetalNextTraceObjectID();
    _device = function.device;
    _usesStageInput=function.stageInputAttributes.count!=0;
    try {
        std::string detail;
        xMetalLibrary *lib = function.library;
        const auto *catalog = lib.catalog;
        const auto chip = _device.chipID;
        const std::string name(function.entryName.UTF8String);
        const auto *signature = lib.storage->signature(name, &detail);
        if (!signature || signature->info.stage != air::Stage::Kernel) {
            fail(error, MTLLibraryErrorUnsupported, @"Missing kernel signature");
            return nil;
        }
        _declaredKernelThreadLimit = signature->threadLimit;
        const NSUInteger deviceLimit = computeLimits(_device).total;
        const NSUInteger threadLimit = signature->threadLimit ?
            std::min<NSUInteger>(deviceLimit, signature->threadLimit) : deviceLimit;
        if (!threadLimit) return nil;
        __attribute__((objc_precise_lifetime)) xMetalFunction *owner = function;
        const auto *variant = owner.variant;
        auto *programs = variant ? &variant->programs : lib.nativePrograms;
        profiles::Request request;
        if (inputs.empty()) _programs = programs->get(air::Stage::Kernel, name, [&](ProgramSet &built) {
            request.ran=true;
            const air::ConstantAssignments empty;
            const auto &values=variant ? variant->bindings : empty;
            auto record = [&](profiles::Op op, air::TextureFormat format) {
                profiles::capture([&] {return profiles::encode(*catalog,name,op,values,{uint32_t(format)});});
            };
            auto direct = catalog->compileDirectBuffers(chip,name,values,detail);
            if (direct && NativeCompute::supports(*direct)) {
                record(profiles::Op::DirectBuffers,air::TextureFormat::RGBA8Unorm);
                if (direct->textureBufferFormat()!=air::TextureFormat::Invalid) {
                    auto compileLinear = [&](air::TextureFormat format, auto &result) {
                        result=catalog->compileDirectBuffers(chip,name,values,detail,format);
                        if (!result || result->textureBufferFormat()!=format || !NativeCompute::supports(*result)) return false;
                        record(profiles::Op::DirectBuffers,format);
                        return true;
                    };
                    if (!compileLinear(air::TextureFormat::BGRA8Unorm,built.bgra) ||
                        !compileLinear(air::TextureFormat::RGBA32Float,built.wide)) return false;
                }
                built.primary = std::move(direct);
                built.directBuffers = true;
                return true;
            }
            if (_usesStageInput) return false;
            detail.clear();
            built.primary = variant ? catalog->compileSpecializedBuffers(chip, name, variant->bindings, detail) :
                                      catalog->compileBuffers(chip, name, detail);
            if (built.primary) {
                if (NativeCompute::supports(*built.primary)) {
                    if (variant) profiles::capture([&] {
                        return profiles::encode(*catalog,name,profiles::Op::SpecializedBuffers,values);
                    });
                    return true;
                }
                detail = "The A840 command encoder cannot submit this compute program";
                return false;
            }
            if (!variant) {
                namespace cs=sm8850gpu::compute;
                auto p=catalog->compileVectorReduction(chip,name,cs::maxReductionX,detail);
                if (p) {
                    if (!cs::supportsVector(*p)) {
                        detail="Unsupported A840 vector reduction resources";
                        return false;
                    }
                    const auto kind=p->vectorReduction();
                    const uint32_t minimum=kind==air::VectorReduction::Texture2D?cs::localX:1;
                    for (uint32_t n=cs::maxReductionX/2;n>=minimum;n/=2) {
                        auto small=catalog->compileVectorReduction(chip,name,n,detail);
                        if (!small || small->vectorReduction()!=kind || !cs::supportsVector(*small)) return false;
                        built.smallerGroups.push_back(std::move(small));
                    }
                    built.primary=std::move(p);
                    return true;
                }
            }
            auto compile = [&](air::TextureFormat format, auto &p) {
                auto op=profiles::Op::DirectTextures;
                p = catalog->compileDirectTextures(chip, name, format, values, detail);
                if (!p) {
                    op=profiles::Op::ImageblockTextures;
                    p = catalog->compileImageblockTextures(chip, name, format, values, detail);
                }
                if (!p) {
                    op=profiles::Op::MipTextures;
                    p = catalog->compileMipTextures(chip, name, format, values, detail);
                }
                if (!p && !variant) {
                    p = catalog->compileTextures(chip, name, format, detail);
                    return p && NativeCompute::supportsTextures(*p);
                }
                if (!p || !NativeCompute::supportsTextures(*p)) return false;
                record(op,format);
                return true;
            };
            return compile(air::TextureFormat::RGBA8Unorm, built.primary) &&
                   compile(air::TextureFormat::BGRA8Unorm, built.bgra) &&
                   (built.primary->textures().mipFilter() || compile(air::TextureFormat::RGBA32Float, built.wide)) &&
                   (!built.primary->textures().imageblockFilter() || compile(air::TextureFormat::RGBA16Float, built.fp16));
        });
        if (_programs && signature->threadLimit) {
            const auto &size = _programs->primary->binary().local_size;
            if (uint64_t(size[0]) * size[1] * size[2] > threadLimit) _programs = {};
        }
        request.finish(profiles::Group::Compute, variant != nullptr, bool(_programs));
        if (!_programs && !kind && (!_usesStageInput || !inputs.empty())) {
            const air::ConstantAssignments empty;
            air::IndirectComputeLayout layout;
            std::string indirectDetail;
            if (inputs.empty() && catalog->inspectIndirectCompute(name, variant ? variant->bindings : empty,
                                                layout, indirectDetail) &&
                layout.enabled() &&
                layout.buffers.size() <= air::IndirectComputeLayout::maxBuffers &&
                layout.samples.size() <= air::IndirectComputeLayout::maxSamples &&
                layout.storages.size() <= air::IndirectComputeLayout::maxStorages &&
                layout.buffers.size() + layout.storages.size() <= XMETAL_IR3_BUFFER_LIMIT) {
                _indirectCompute = YES;
                _indirectLibrary = lib;
                _indirectEntry = name;
                _indirectVariant = owner.variantRef;
                _indirectTemplate = std::move(layout);
                _indirectCache = programs->indirectCache(name);
                if (_indirectTemplate.imageblockSampleLength) {
                    constexpr auto side = air::IndirectComputeLayout::tileSide;
                    if (threadLimit < side * side) {
                        fail(error, MTLLibraryErrorUnsupported, @"Kernel thread limit below imageblock tile size");
                        return nil;
                    }
                    _indirectMaxThreads = side * side;
                    _indirectRequiredThreads = MTLSizeMake(side, side, 1);
                } else {
                    _indirectMaxThreads = threadLimit;
                    _indirectRequiredThreads = MTLSizeMake(0, 0, 0);
                }
                logIndirectLayout(_indirectTemplate);
                return self;
            }
            if (detail.empty() && !indirectDetail.empty()) detail = std::move(indirectDetail);
            air::GeneralComputeLayout genLayout;
            std::string generalDetail;
            if (catalog->inspectGeneralCompute(name, variant ? variant->bindings : empty,
                                               genLayout, generalDetail, nullptr, inputs) &&
                genLayout.enabled() &&
                genLayout.buffers.size() <= air::GeneralComputeLayout::maxBuffers &&
                genLayout.samples.size() <= air::GeneralComputeLayout::maxSamples &&
                genLayout.validSampleTable(genLayout.boundSamplerCount(),true) &&
                genLayout.storages.size() <= air::GeneralComputeLayout::maxStorages &&
                genLayout.samplers.size() <= air::GeneralComputeLayout::maxSamplers &&
                genLayout.ssboCount() + genLayout.imageCount() <= XMETAL_IR3_BUFFER_LIMIT) {
                std::vector<air::FunctionBinding> bindings;
                if (!catalog->reflectBindings(name,variant ? &variant->bindings : nullptr,bindings,generalDetail)) return nil;
                for (const auto &binding:bindings)
                    if (binding.used && binding.layout.kind=="air.visible_function_table" && binding.layout.index<31)
                        _visibleTableMask|=1u<<binding.layout.index;
                if (genLayout.dualMip && threadLimit < 400) {
                    fail(error, MTLLibraryErrorUnsupported, @"Kernel thread limit below dual-mip tile size");
                    return nil;
                }
                _generalCompute = YES;
                _generalLibrary = lib;
                _generalEntry = name;
                _generalVariant = owner.variantRef;
                _generalTemplate = std::move(genLayout);
                _generalStageInputs = inputs;
                // Each descriptor owns its own in-memory variants. The
                // persistent stage cache also keys the full input layout.
                _generalCache = inputs.empty() ? programs->generalCache(name) :
                    std::make_shared<GeneralVariantCache>(_generalVariant);
                _generalMaxThreads = threadLimit;
                _generalRequiredThreads = MTLSizeMake(0, 0, 0);
                logGeneralLayout(_generalTemplate);
                return self;
            }
            if (!generalDetail.empty()) detail = std::move(generalDetail);
        }
        if (!_programs) {
            NSString *reason = [NSString stringWithUTF8String:detail.c_str()];
            fail(error, MTLLibraryErrorUnsupported,
                 reason.length ? reason : @"Unsupported xMetal compute program");
            return nil;
        }
        if (!kind && !_usesStageInput) {
            _generalLibrary = lib;
            _generalEntry = name;
            _generalVariant = owner.variantRef;
            _generalMaxThreads = threadLimit;
            _generalRequiredThreads = MTLSizeMake(0, 0, 0);
        }
        // Check the private profile even on a program cache hit. No public
        // compute or indirect pipeline may obtain a narrowing or strided scanout dispatch.
        const uint8_t actualKind = sm8850gpu::compute::packsWords(*_programs->primary) ? 1u :
                                   sm8850gpu::compute::stridedScanout(*_programs->primary) ? 2u : 0u;
        if (kind != actualKind) {
            fail(error, MTLLibraryErrorUnsupported, @"Unsupported compute buffer layout");
            return nil;
        }
        if (auto status = _programs->prepare(_device.session)) {
            fail(error, MTLLibraryErrorInternal,
                 [NSString stringWithFormat:@"Could not upload compute program (0x%x)", unsigned(status)]);
            return nil;
        }
    } catch (const std::bad_alloc &) {
        fail(error, MTLLibraryErrorInternal, @"Could not allocate native compiler resources");
        return nil;
    }
    return self;
}
- (NSUInteger)declaredKernelThreadLimit { return _declaredKernelThreadLimit; }
- (BOOL)isIndirectCompute { return _indirectCompute; }
- (const air::IndirectComputeLayout *)indirectTemplate { return _indirectCompute ? &_indirectTemplate : nullptr; }
- (BOOL)isGeneralCompute { return _generalCompute; }
- (BOOL)visibleTableAtIndex:(unsigned)index
{
    return index<31 && (_visibleTableMask&(1u<<index));
}
- (BOOL)configureGeneralLinks:(MTLLinkedFunctions *)linked
{
    if (!_generalCompute || !_generalLinks.empty() || (_visibleTableMask && linked.privateFunctions.count) ||
        linked.functions.count + linked.privateFunctions.count > 16) return NO;
    try {
        auto owners = [NSMutableArray array];
        air::v2::VisibleLinks definitions;
        for (NSArray *list in @[linked.functions ?: @[], linked.privateFunctions ?: @[]]) {
            for (xMetalFunction *f in list) {
                if (object_getClass(f)!=xMetalFunction.class || f.device!=_device ||
                    f.functionType!=MTLFunctionTypeVisible || f.functionConstantsDictionary.count ||
                    !f.library.catalog || !f.entryName.UTF8String || !f.name.UTF8String ||
                    strlen(f.name.UTF8String)!=[f.name lengthOfBytesUsingEncoding:NSUTF8StringEncoding])
                    return NO;
                air::v2::VisibleLink link{};
                link.reference=f.name.UTF8String;
                link.function=f.entryName.UTF8String;
                link.sourceLibrary=f.library.catalog;
                if (auto v=f.variantRef) link.constants=v->bindings;
                for (const auto &d:definitions) if (d.reference==link.reference) return NO;
                definitions.push_back(std::move(link));
                [owners addObject:f];
            }
        }
        if (definitions.empty()) return NO;
        // The library's normal key only identifies the entry and constants.
        // A linked PSO owns its definitions and all of its variants.
        _generalCache=std::make_shared<GeneralVariantCache>(_generalVariant);
        _linkOwners=[owners copy];
        _generalLinks=std::move(definitions);
        return YES;
    } catch (const std::bad_alloc &) {
        return NO;
    }
}
- (const air::GeneralComputeLayout *)generalTemplate
{
    return (_generalCompute || _generalTemplate.enabled()) ? &_generalTemplate : nullptr;
}
- (BOOL)enableGeneralFallback
{
    if (_generalCompute) return YES;
    @synchronized (self) {
        if (_generalTemplate.enabled()) return YES;
        if (_generalFallbackChecked || !_generalLibrary || !_generalLibrary.catalog || _generalEntry.empty())
            return NO;
        _generalFallbackChecked = YES;
        const air::ConstantAssignments empty;
        const auto &constants = _generalVariant ? _generalVariant->bindings : empty;
        air::GeneralComputeLayout layout;
        std::string detail;
        if (!_generalLibrary.catalog->inspectGeneralCompute(_generalEntry, constants, layout, detail) ||
            !layout.enabled() ||
            layout.buffers.size() > air::GeneralComputeLayout::maxBuffers ||
            layout.samples.size() > air::GeneralComputeLayout::maxSamples ||
            !layout.validSampleTable(layout.boundSamplerCount(),true) ||
            layout.storages.size() > air::GeneralComputeLayout::maxStorages ||
            layout.samplers.size() > air::GeneralComputeLayout::maxSamplers ||
            layout.ssboCount() + layout.imageCount() > XMETAL_IR3_BUFFER_LIMIT)
            return NO;
        auto *programs = _generalVariant ? &_generalVariant->programs : _generalLibrary.nativePrograms;
        _generalTemplate = std::move(layout);
        _generalCache = programs->generalCache(_generalEntry);
        logGeneralLayout(_generalTemplate);
        return YES;
    }
}
- (BOOL)configureGeneralMaxThreads:(NSUInteger)requestedMax required:(MTLSize)required
                   multipleOfWidth:(BOOL)multipleOfWidth
{
    if (!_generalCompute) return NO;
    const auto limits = computeLimits(_device);
    if (!limits.total) return NO;
    if (requestedMax > limits.total) return NO;
    const NSUInteger maxThreads = std::min(requestedMax ? requestedMax : NSUInteger(limits.total), _generalMaxThreads);
    if (!maxThreads) return NO;
    if (multipleOfWidth && (maxThreads % 64)) return NO;
    if (required.width || required.height || required.depth) {
        if (!required.width || !required.height || !required.depth ||
            required.width > maxThreads || required.height > maxThreads || required.depth > maxThreads)
            return NO;
        const uint64_t xy = uint64_t(required.width) * required.height;
        if (xy > maxThreads || xy * required.depth > maxThreads) return NO;
        if (multipleOfWidth && ((xy * required.depth) % 64)) return NO;
    }
    if (_generalTemplate.dualMip && (maxThreads<400 || multipleOfWidth ||
        (required.width && (required.width!=20 || required.height!=20 || required.depth!=1)))) return NO;
    _generalMaxThreads = maxThreads;
    _generalRequiredThreads = required;
    return YES;
}
- (LiveProgram)generalVariantForLocalSize:(std::array<uint32_t, 3>)localSize
                           storageFormats:(const std::array<air::TextureFormat, 128> &)imageFormats
                         threadgroupBytes:(const std::array<uint32_t, 31> &)tgBytes
                           nonUniformGrid:(BOOL)nonUniform
                                   status:(IOReturn *)statusOut
{
    return [self generalVariantForLocalSize:localSize storageFormats:imageFormats threadgroupBytes:tgBytes
                           nonUniformGrid:nonUniform layout:_generalTemplate status:statusOut];
}
- (LiveProgram)generalVariantForLocalSize:(std::array<uint32_t, 3>)localSize
                           storageFormats:(const std::array<air::TextureFormat, 128> &)imageFormats
                         threadgroupBytes:(const std::array<uint32_t, 31> &)tgBytes
                           nonUniformGrid:(BOOL)nonUniform
                                   layout:(const air::GeneralComputeLayout &)layout
                                   status:(IOReturn *)statusOut
{
    if (statusOut) *statusOut = kIOReturnSuccess;
    if (!layout.enabled() || !_generalCache || !_generalLibrary.catalog ||
        (layout.dualMip && (localSize!=std::array<uint32_t,3>{20,20,1} || nonUniform ||
         !air::GeneralComputeLayout::dualMipFormat(imageFormats[1])))) {
        if (statusOut) *statusOut = kIOReturnBadArgument;
        return {};
    }
    constexpr uint32_t simdWidth = 64;
    const auto chip = _device.chipID;
    IOReturn uploadErr = kIOReturnSuccess;
    try {
        std::vector<air::TextureFormat> keyFormats;
        keyFormats.reserve(layout.storages.size());
        for (const auto &slot : layout.storages) {
            if (slot.index >= imageFormats.size()) {
                if (statusOut) *statusOut = kIOReturnBadArgument;
                return {};
            }
            keyFormats.push_back(imageFormats[slot.index]);
        }
        std::vector<uint32_t> keyTgBytes;
        keyTgBytes.reserve(layout.threadgroupMemory.size());
        for (const auto &slot : layout.threadgroupMemory) {
            if (slot.index >= tgBytes.size()) {
                if (statusOut) *statusOut = kIOReturnBadArgument;
                return {};
            }
            keyTgBytes.push_back(tgBytes[slot.index]);
        }
        const GeneralVariantKey key{
            localSize, simdWidth, generalComputeABI(chip), bool(nonUniform),
            std::move(keyFormats), std::move(keyTgBytes), layout.recordTables
        };
        const air::ConstantAssignments empty;
        const auto &constants = _generalVariant ? _generalVariant->bindings : empty;
        profiles::Request request;
        auto built = _generalCache->getOrCompile(key, _device.session, [&]() -> std::unique_ptr<air::Shader> {
            request.ran=true;
            std::string compileErr;
            auto shader = _generalLibrary.catalog->compileLinkedGeneralCompute(
                chip, _generalEntry, constants, localSize, simdWidth,
                imageFormats, tgBytes, bool(nonUniform), compileErr, _generalStageInputs, _generalLinks, layout.recordTables);
            if (!shader || !NativeCompute::supportsGeneral(*shader)) return {};
            const auto &compiled = shader->generalCompute();
            if (compiled.localSize != localSize || compiled.simdWidth != simdWidth ||
                compiled.nonUniformGrid != bool(nonUniform) ||
                compiled.imageblockSampleLength != layout.imageblockSampleLength ||
                compiled.dualMip != layout.dualMip ||
                compiled.subsampledImageblock != layout.subsampledImageblock ||
                compiled.buffers.size() < layout.buffers.size() ||
                compiled.sampleRange != layout.sampleRange ||
                compiled.sampleSpans != layout.sampleSpans ||
                !compiled.matchesSamplerSources(layout) ||
                compiled.samples.size() < layout.samples.size() ||
                (layout.bindlessReads() && compiled.samples.size()!=layout.samples.size() &&
                 compiled.samples.size()!=2*layout.samples.size()) ||
                compiled.storages.size() != layout.storages.size())
                return {};
            for (size_t i = 0; i < compiled.buffers.size(); ++i) {
                const auto &a = compiled.buffers[i];
                if (i >= layout.buffers.size()) {
                    if (a.slot!=i || a.argumentBuffer==UINT32_MAX || !compiled.validBufferSource(a)) return {};
                    continue;
                }
                const auto &b = layout.buffers[i];
                if (a.slot!=i || a.index!=b.index || a.write!=b.write || a.argumentBuffer!=b.argumentBuffer ||
                    !(a.scalarRow==b.scalarRow) || (b.scalarRow.stride && a.minimumBytes!=b.minimumBytes))
                    return {};
                if (b.argumentBuffer!=UINT32_MAX &&
                    (!compiled.validBufferSource(a) || !a.read || a.write || a.pointerCount ||
                     a.constantBuffer!=b.constantBuffer || a.minimumBytes!=b.minimumBytes ||
                     a.alignment!=b.alignment || a.argumentOffset!=b.argumentOffset)) return {};
            }
            for (size_t i = 0; i < compiled.samples.size(); ++i) {
                const auto a=compiled.sampleAt(uint32_t(i));
                if (i>=layout.samples.size()) {
                    if (a.slot!=i || a.sparseSource>=layout.samples.size() ||
                        !compiled.validSampleSource(a)) return {};
                    continue;
                }
                const auto &b=layout.samples[i];
                if (a.sparseSource!=UINT32_MAX || a.slot != i || a.index != b.index || a.dimension != b.dimension || a.array != b.array ||
                    a.unsignedInteger != b.unsignedInteger || a.sampleAccess != b.sampleAccess ||
                    a.depth != b.depth || a.argumentBuffer!=b.argumentBuffer || a.argumentOffset!=b.argumentOffset)
                    return {};
            }
            for (size_t i = 0; i < compiled.storages.size(); ++i) {
                const auto &a = compiled.storages[i], &b = layout.storages[i];
                if (a.slot != i || a.index != b.index || a.format != imageFormats[b.index] ||
                    a.dimension != b.dimension || a.array != b.array || a.read != b.read ||
                    a.unsignedInteger != b.unsignedInteger || a.argumentBuffer!=b.argumentBuffer ||
                    a.argumentOffset!=b.argumentOffset || !compiled.validStorageSource(a))
                    return {};
            }
            for (const auto &s : compiled.samplers) {
                if (s.inlineBound) continue;
                bool found = false;
                for (const auto &t : layout.samplers)
                    if (!t.inlineBound && t.index==s.index && t.argumentBuffer==s.argumentBuffer &&
                        t.argumentOffset==s.argumentOffset && compiled.validSamplerSource(s)) {
                        found=true;
                        break;
                    }
                if (!found) return {};
            }
            return shader;
        }, &uploadErr);
        request.finish(profiles::Group::General, bool(_generalVariant), bool(built));
        // XFC1 does not describe external libraries. Recording this as an
        // unlinked kernel could replay a different program.
        if (request.ran && built && _generalLinks.empty()) profiles::capture([&] {
            return profiles::encode(*_generalLibrary.catalog, _generalEntry, profiles::Op::General, constants,
                                    profiles::generalParams(localSize,simdWidth,bool(nonUniform),imageFormats,tgBytes,
                                                            _generalStageInputs));
        });
        if (!built) {
            const IOReturn code = uploadErr ?: kIOReturnUnsupported;
            if (statusOut) *statusOut = code;
            const uint32_t fmt0 = layout.storages.empty() ? 0u :
                uint32_t(imageFormats[layout.storages[0].index]);
            logGeneralFailure("variant", code, MTLSizeMake(localSize[0], localSize[1], localSize[2]),
                              uint32_t(layout.buffers.size()),
                              layout.sampleCount(),
                              uint32_t(layout.storages.size()),
                              layout.boundSamplerCount(), fmt0, nonUniform);
            return {};
        }
        return built;
    } catch (const std::bad_alloc &) {
        if (statusOut) *statusOut = kIOReturnNoMemory;
        return {};
    }
}
- (BOOL)configureIndirectMaxThreads:(NSUInteger)requestedMax required:(MTLSize)required
                    multipleOfWidth:(BOOL)multipleOfWidth
{
    if (!_indirectCompute) return NO;
    const auto limits = computeLimits(_device);
    if (!limits.total) return NO;
    if (requestedMax > limits.total) return NO;
    const NSUInteger maxThreads = std::min(requestedMax ? requestedMax : NSUInteger(limits.total), _indirectMaxThreads);
    if (!maxThreads) return NO;
    if (multipleOfWidth && (maxThreads % 32)) return NO;
    if (required.width || required.height || required.depth) {
        if (!required.width || !required.height || !required.depth ||
            required.width > maxThreads || required.height > maxThreads || required.depth > maxThreads)
            return NO;
        const uint64_t xy = uint64_t(required.width) * required.height;
        if (xy > maxThreads || xy * required.depth > maxThreads) return NO;
        if (multipleOfWidth && ((xy * required.depth) % 32)) return NO;
    }
    if (_indirectTemplate.imageblockSampleLength) {
        constexpr auto side = air::IndirectComputeLayout::tileSide;
        return maxThreads >= side * side &&
               (!required.width || (required.width == side && required.height == side && required.depth == 1));
    }
    _indirectMaxThreads = maxThreads;
    _indirectRequiredThreads = required;
    return YES;
}
- (LiveProgram)indirectVariantForLocalSize:(std::array<uint32_t, 3>)localSize
                            storageFormats:(const std::vector<air::TextureFormat> &)formats
                                    status:(IOReturn *)statusOut
{
    if (statusOut) *statusOut = kIOReturnSuccess;
    if (!_indirectCompute || !_indirectCache || !_indirectLibrary.catalog ||
        formats.size() != _indirectTemplate.storages.size()) {
        if (statusOut) *statusOut = kIOReturnBadArgument;
        return {};
    }
    constexpr uint32_t simdWidth = 32;
    const auto chip = _device.chipID;
    const IndirectVariantKey key{localSize, simdWidth, indirectComputeABI(chip), formats};
    IOReturn uploadErr = kIOReturnSuccess;
    try {
        std::vector<air::v2::ArgumentImageFormat> argImages;
        argImages.reserve(formats.size());
        for (size_t i = 0; i < formats.size(); ++i) {
            const auto &slot = _indirectTemplate.storages[i];
            argImages.push_back({slot.buffer, slot.index, slot.offset, formats[i]});
        }
        const air::ConstantAssignments empty;
        const auto &constants = _indirectVariant ? _indirectVariant->bindings : empty;
        profiles::Request request;
        auto built = _indirectCache->getOrCompile(key, _device.session, [&]() -> std::unique_ptr<air::Shader> {
            request.ran=true;
            std::string compileErr;
            auto shader = _indirectLibrary.catalog->compileIndirectCompute(
                chip, _indirectEntry, constants, localSize, simdWidth, argImages, compileErr);
            if (!shader || !NativeCompute::supportsIndirect(*shader)) return {};
            const auto &compiled = shader->indirectCompute();
            if (compiled.localSize != localSize || compiled.simdWidth != simdWidth ||
                compiled.imageblockSampleLength != _indirectTemplate.imageblockSampleLength ||
                compiled.extentBuffer != _indirectTemplate.extentBuffer ||
                compiled.buffers.size() != _indirectTemplate.buffers.size() ||
                compiled.samples.size() != _indirectTemplate.samples.size() ||
                compiled.storages.size() != _indirectTemplate.storages.size())
                return {};
            for (size_t i = 0; i < compiled.buffers.size(); ++i) {
                const auto &a = compiled.buffers[i], &b = _indirectTemplate.buffers[i];
                if (a.slot != i || a.index != b.index || a.minimumBytes != b.minimumBytes ||
                    a.alignment != b.alignment || a.argumentBuffer != b.argumentBuffer)
                    return {};
            }
            for (size_t i = 0; i < compiled.samples.size(); ++i) {
                const auto &a = compiled.samples[i], &b = _indirectTemplate.samples[i];
                if (a.slot != i || a.buffer != b.buffer || a.index != b.index ||
                    a.offset != b.offset || a.dimension != b.dimension)
                    return {};
            }
            for (size_t i = 0; i < compiled.storages.size(); ++i) {
                const auto &a = compiled.storages[i], &b = _indirectTemplate.storages[i];
                if (a.slot != i || a.buffer != b.buffer || a.index != b.index ||
                    a.offset != b.offset || a.format != formats[i])
                    return {};
            }
            return shader;
        }, &uploadErr);
        request.finish(profiles::Group::Indirect, bool(_indirectVariant), bool(built));
        if (request.ran && built) profiles::capture([&] {
            return profiles::encode(*_indirectLibrary.catalog, _indirectEntry, profiles::Op::Indirect, constants,
                                    profiles::indirectParams(localSize,simdWidth,argImages));
        });
        if (!built) {
            const IOReturn code = uploadErr ?: kIOReturnUnsupported;
            if (statusOut) *statusOut = code;
            logIndirectFailure("variant", code, MTLSizeMake(localSize[0], localSize[1], localSize[2]),
                               uint32_t(_indirectTemplate.buffers.size()),
                               uint32_t(_indirectTemplate.samples.size()),
                               uint32_t(_indirectTemplate.storages.size()),
                               formats.empty() ? 0u : uint32_t(formats[0]),
                               formats.size() > 1 ? uint32_t(formats[1]) : 0u);
            return {};
        }
        return built;
    } catch (const std::bad_alloc &) {
        if (statusOut) *statusOut = kIOReturnNoMemory;
        return {};
    }
}
- (BOOL)pinPrograms:(BorrowedResources::Programs &)programs
{
    if (_indirectCompute) {
        if (!_indirectCache) return NO;
        _indirectCache->pinAll(programs);
        return YES;
    }
    if (_generalCompute) {
        if (!_generalCache) return NO;
        _generalCache->pinAll(programs);
        return YES;
    }
    if (!_programs) return NO;
    programs.push_back(_programs);
    if (_generalCache) _generalCache->pinAll(programs);
    return YES;
}
- (const air::Shader *)program { return _programs ? _programs->primary.get() : nullptr; }
- (const air::Shader *)programForThreads:(MTLSize)threads
{
    if (!_programs || threads.depth!=1 || threads.width>UINT32_MAX || threads.height>UINT32_MAX) return nullptr;
    return _programs->groupProgram(uint32_t(threads.width),uint32_t(threads.height));
}
- (BOOL)usesIndirectSource { return _programs && _programs->primary->sourcePointerOffset()!=UINT32_MAX; }
- (const air::Shader *)programForStorage:(air::TextureFormat)format
{
    if (!_programs || format == air::TextureFormat::Invalid) return nullptr;
    if (_programs->primary->textures().format == format ||
        _programs->primary->textureBufferFormat() == format) return _programs->primary.get();
    if (format == air::TextureFormat::BGRA8Unorm) return _programs->bgra.get();
    if (format == air::TextureFormat::RGBA32Float) return _programs->wide.get();
    if (format == air::TextureFormat::RGBA16Float) return _programs->fp16.get();
    return nullptr;
}
- (NSUInteger)maxTotalThreadsPerThreadgroup
{
    if (_indirectCompute) return _indirectMaxThreads;
    if (_generalCompute) return _generalTemplate.dualMip ? 400 : _generalMaxThreads;
    const auto &size = _programs->primary->binary().local_size;
    return size[0] * size[1] * size[2];
}
- (NSUInteger)threadExecutionWidth
{
    if (_indirectCompute) return 32;
    if (_generalCompute) return 64;
    return _programs->primary->textures().imageblockFilter() ? 32 : _programs->primary->binary().subgroup_size;
}
- (NSUInteger)allocatedSize
{
    if (_indirectCompute) return _indirectCache ? _indirectCache->allocatedSize() : 0;
    if (_generalCompute) return _generalCache ? _generalCache->allocatedSize() : 0;
    return _programs->allocatedSize() + (_generalCache ? _generalCache->allocatedSize() : 0);
}
- (MTLResourceID)gpuResourceID { return xMetalIDForResource(self.device,self); }
- (uint64_t)resourceIndex { return _traceID; }
- (uint64_t)uniqueIdentifier { return _traceID; }
- (uint64_t)gpuHandle { return self.gpuResourceID._impl; }
- (MTLComputePipelineReflection *)reflection { return objc_getAssociatedObject(self,@selector(reflection)); }
- (MTLShaderValidation)shaderValidation { return MTLShaderValidationDisabled; }
- (MTLForwardProgressUsage)forwardProgressUsage { return MTLForwardProgressUsageWeak; }
- (MTLSize)requiredThreadsPerThreadgroup
{
    if (_indirectCompute) return _indirectRequiredThreads;
    if (_generalCompute && _generalTemplate.dualMip) return MTLSizeMake(20,20,1);
    if (_generalCompute) return _generalRequiredThreads;
    if (!_programs->smallerGroups.empty()) return MTLSizeMake(0,0,0);
    const auto &s = _programs->primary->binary().local_size;
    return MTLSizeMake(s[0],s[1],s[2]);
}
- (NSUInteger)staticThreadgroupMemoryLength
{
    if (_indirectCompute) return 0;
    if (_generalCompute && _generalTemplate.dualMip) return 20*20*8;
    if (_generalCompute) return _generalTemplate.sharedBytes;
    return _programs->primary->vectorReduction()==air::VectorReduction::None ?
        _programs->primary->binary().shared_bytes : 0;
}
- (NSUInteger)recommendedPersistentThreadgroupsPerGridForThreadsPerThreadgroup:(MTLSize)size
{
    if (_indirectCompute || _generalCompute) return 0;
    const auto &v=_programs->primary->binary();
    const auto &s=v.local_size;
    if (size.width!=s[0] || size.height!=s[1] || size.depth!=s[2] || !v.subgroup_size) return 0;
    // A840 schedules in pairs of waves per SP. ir3's max_waves includes shared memory and register pressure.
    constexpr NSUInteger granularity=2, cores=6;
    const NSUInteger threads=size.width*size.height*size.depth, quantum=granularity*v.subgroup_size;
    const NSUInteger waves=((threads+quantum-1)/quantum)*granularity;
    return waves ? cores*(v.max_waves/waves) : 0;
}
- (NSUInteger)imageblockMemoryLengthForDimensions:(MTLSize)dimensions
{
    const NSUInteger bytes = _indirectCompute ? _indirectTemplate.imageblockSampleLength :
                             _generalCompute ? _generalTemplate.imageblockSampleLength :
                                               _programs->primary->textures().imageblockSampleLength;
    if (!bytes) return 0;
    if (dimensions.depth != 1 || !dimensions.width || !dimensions.height ||
        dimensions.width > NSUIntegerMax / bytes ||
        dimensions.height > NSUIntegerMax / (bytes * dimensions.width))
        [NSException raise:NSInvalidArgumentException format:@"Invalid 2D imageblock dimensions"];
    return bytes * dimensions.width * dimensions.height;
}
@end

#include "xMetalVectorDispatch.inc"

@interface xMetalDispatch : NSObject <xMetalRecordedWork>
@property(nonatomic) BOOL inlineSource;
@property(nonatomic,strong) id scene;
- (instancetype)initWithState:(xMetalComputePipelineState *)state groups:(uint32_t)groups
                        source:(xMetalBuffer *)src offset:(NSUInteger)from
                   destination:(xMetalBuffer *)dst offset:(NSUInteger)to;
@end

@implementation xMetalDispatch {
    xMetalComputePipelineState *_state;
    xMetalBuffer *_src, *_dst;
    NSMutableArray *_childScenes;
    NSUInteger _from, _to;
    uint32_t _groups;
}
- (instancetype)initWithState:(xMetalComputePipelineState *)state groups:(uint32_t)groups
                        source:(xMetalBuffer *)src offset:(NSUInteger)from
                   destination:(xMetalBuffer *)dst offset:(NSUInteger)to
{
    if ((self = [super init])) {
        _state = state;
        _groups = groups;
        _src = src;
        _dst = dst;
        _from = from;
        _to = to;
    }
    return self;
}
- (xMetalResolveWork)borrowResources:(BorrowedResources &)bindings
{
    if (_inlineSource) bindings.keepUpload(_src);
    const auto src = bindings.bind(_src), dst = bindings.bind(_dst);
    const auto groups = _groups;
    const auto from = _from, to = _to;
    const auto state = bindings.pipeline(_state);
    return ^id<xMetalRecordedWork>(NSArray *objects) {
        return [[xMetalDispatch alloc] initWithState:state(objects) groups:groups source:src(objects) offset:from
                                           destination:dst(objects) offset:to];
    };
}
- (IOReturn)appendToBatch:(Session::Batch &)batch
{
    if (!_scene) return NativeCompute::append(batch,*_state.program,*_src.backing,_from,*_dst.backing,_to,_groups);
    try {
        const auto *ray=_state.program->rayQuery();
        if (!ray) return kIOReturnBadArgument;
        if (ray->instanced) _childScenes=[NSMutableArray array];
        std::vector<const Buffer *> children;
        const auto *scene=xMetalResolveScene(_state.device,_scene,batch,ray->instanced,_childScenes,children);
        if (!scene) return kIOReturnBadArgument;
        return NativeCompute::appendGrid(batch,*_state.program,*_src.backing,_from,*_dst.backing,_to,_groups,scene,children);
    } catch (const std::bad_alloc &) { return kIOReturnNoMemory; }
}
@end

@interface xMetalTextureDispatch : NSObject <xMetalRecordedWork>
- (void)bindUniform:(xMetalBuffer *)buffer offset:(NSUInteger)offset upload:(BOOL)upload atIndex:(unsigned)i;
- (instancetype)initWithState:(xMetalComputePipelineState *)state groups:(MTLSize)groups
                       textures:(NSArray<xMetalTexture *> *)textures imageblock:(MTLSize)imageblock;
@end

@implementation xMetalTextureDispatch {
    xMetalComputePipelineState *_state;
    NSArray<xMetalTexture *> *_textures;
    xMetalBuffer *_uniforms[2];
    NSUInteger _offsets[2];
    bool _uploads[2];
    MTLSize _groups, _imageblock;
}
- (void)bindUniform:(xMetalBuffer *)buffer offset:(NSUInteger)offset upload:(BOOL)upload atIndex:(unsigned)i
{
    _uniforms[i] = buffer;
    _offsets[i] = offset;
    _uploads[i] = upload;
}
- (instancetype)initWithState:(xMetalComputePipelineState *)state groups:(MTLSize)groups
                       textures:(NSArray<xMetalTexture *> *)textures imageblock:(MTLSize)imageblock
{
    if ((self = [super init])) {
        _state = state;
        _textures = [textures copy];
        _imageblock = imageblock;
        _groups = groups;
    }
    return self;
}
- (xMetalResolveWork)borrowResources:(BorrowedResources &)bindings
{
    std::array<BorrowedResources::Handle<xMetalTexture>, 3> refs{};
    const auto count = _textures.count;
    if (!count || count > refs.size()) return nil;
    for (NSUInteger i = 0; i < count; ++i) refs[i] = bindings.bind(_textures[i]);
    std::array<BorrowedResources::Handle<xMetalBuffer>,2> uniforms;
    std::array<NSUInteger,2> offsets;
    for (unsigned i = 0; i < uniforms.size(); ++i) {
        if (_uploads[i]) bindings.keepUpload(_uniforms[i]);
        uniforms[i] = bindings.bind(_uniforms[i]);
        offsets[i] = _offsets[i];
    }
    const auto state = bindings.pipeline(_state);
    const auto groups = _groups, imageblock = _imageblock;
    return ^id<xMetalRecordedWork>(NSArray *objects) {
        auto *textures = [NSMutableArray<xMetalTexture *> arrayWithCapacity:count];
        for (NSUInteger i = 0; i < count; ++i) [textures addObject:refs[i](objects)];
        auto *work = [[xMetalTextureDispatch alloc] initWithState:state(objects) groups:groups
                                                        textures:textures imageblock:imageblock];
        for (unsigned i = 0; i < uniforms.size(); ++i)
            [work bindUniform:uniforms[i](objects) offset:offsets[i] upload:NO atIndex:i];
        return work;
    };
}
- (const air::Shader *)fillViews:(NativeCompute::TextureView *)views
{
    const auto format = storageFormat(_textures.firstObject.pixelFormat);
    const auto *program = [_state programForStorage:format];
    if (!program || _textures.count > 3 || _textures.count != program->textures().readCount + 1)
        return nullptr;
    const auto &layout = program->textures();
    for (NSUInteger i = 0; i < _textures.count; ++i) {
        auto *t = _textures[i];
        const auto index = i == layout.readCount ? layout.writeIndex : layout.readIndex[i];
        views[i] = {t.backing, storageFormat(t.pixelFormat), index, shaderUsage(t.usage),
                    uint32_t(t.width), uint32_t(t.height), t.bytesPerRow, uint32_t(t.mipmapLevelCount),
                    {}, sampledSwizzle(t.swizzle)};
        // Only an offset-zero whole-buffer attachment has the same
        // checked layout as a dedicated image. Keep the original Buffer
        // for alias detection, lease synchronization and retirement.
        if (t.buffer && !wholeBufferTexture(t)) views[i].bufferOffset = t.bufferOffset;
    }
    return program;
}
- (IOReturn)appendToBatch:(Session::Batch &)batch
{
    if (_state.program->textureBufferFormat()!=air::TextureFormat::Invalid) {
        if (_textures.count!=2) return kIOReturnBadArgument;
        auto *a=_textures[0], *b=_textures[1];
        const auto format=storageFormat(a.pixelFormat);
        const auto *p=[_state programForStorage:format];
        if (!p || p->textureBufferFormat()!=format || !a.buffer || !b.buffer ||
            storageFormat(b.pixelFormat)!=air::textureBufferOutput(format) ||
            !a.backing || !b.backing || a.backing==b.backing ||
            uint64_t(_groups.width)*64>std::min(a.width,b.width)) return kIOReturnBadArgument;
        return NativeCompute::append(batch,*p,*a.backing,a.bufferOffset,*b.backing,b.bufferOffset,
                                     uint32_t(_groups.width));
    }
    NativeCompute::TextureView views[3]{};
    const auto *program = [self fillViews:views];
    if (!program) return kIOReturnBadArgument;
    NativeCompute::Uniforms uniforms{};
    if (program->textures().imageblockFilter()) {
        const auto &slots = program->interpolated().buffers;
        if (slots.size() > uniforms.size()) return kIOReturnBadArgument;
        for (unsigned i = 0; i < slots.size(); ++i) {
            if (slots[i].index != i || !_uniforms[i].backing) return kIOReturnBadArgument;
            uniforms[i] = {_uniforms[i].backing, _offsets[i], slots[i].bytes};
        }
    }
    return NativeCompute::appendTextures(batch, *program, views, uint32_t(_textures.count),
        uint32_t(_groups.width), uint32_t(_groups.height), uint32_t(_imageblock.width), uint32_t(_imageblock.height),
        nullptr, uniforms);
}
@end

@interface xMetalIndirectComputeDispatch : NSObject <xMetalRecordedWork>
- (instancetype)initWithState:(xMetalComputePipelineState *)state groups:(MTLSize)groups threads:(MTLSize)threads
                 readTextures:(NSSet<xMetalTexture *> *)readTextures
                writeTextures:(NSSet<xMetalTexture *> *)writeTextures;
- (void)bindBuffer:(xMetalBuffer *)buffer offset:(NSUInteger)offset index:(uint32_t)index upload:(BOOL)upload;
@end

@implementation xMetalIndirectComputeDispatch {
    xMetalComputePipelineState *_state;
    LiveProgram _activeVariant;
    uint32_t _bufferCount;
    uint32_t _bufferIndices[air::IndirectComputeLayout::maxBuffers];
    xMetalBuffer *_buffers[air::IndirectComputeLayout::maxBuffers];
    NSUInteger _offsets[air::IndirectComputeLayout::maxBuffers];
    bool _inline[air::IndirectComputeLayout::maxBuffers];
    NSSet<xMetalTexture *> *_readTextures;
    NSSet<xMetalTexture *> *_writeTextures;
    MTLSize _groups, _threads;
}
- (instancetype)initWithState:(xMetalComputePipelineState *)state groups:(MTLSize)groups threads:(MTLSize)threads
                 readTextures:(NSSet<xMetalTexture *> *)readTextures
                writeTextures:(NSSet<xMetalTexture *> *)writeTextures
{
    if ((self = [super init])) {
        _state = state;
        _groups = groups;
        _threads = threads;
        _readTextures = [readTextures copy];
        _writeTextures = [writeTextures copy];
    }
    return self;
}
- (void)bindBuffer:(xMetalBuffer *)buffer offset:(NSUInteger)offset index:(uint32_t)index upload:(BOOL)upload
{
    if (_bufferCount >= air::IndirectComputeLayout::maxBuffers) return;
    const uint32_t slot = _bufferCount++;
    _bufferIndices[slot] = index;
    _buffers[slot] = buffer;
    _offsets[slot] = offset;
    _inline[slot] = upload;
}
- (BOOL)maySplitBatch { return YES; }
- (xMetalResolveWork)borrowResources:(BorrowedResources &)bindings
{
    constexpr uint32_t maxBufs = air::IndirectComputeLayout::maxBuffers;
    if (!_bufferCount || _bufferCount > maxBufs) return nil;
    const auto state = bindings.pipeline(_state);
    std::array<BorrowedResources::Handle<xMetalBuffer>, maxBufs> bufHandles{};
    std::array<uint32_t, maxBufs> indices{};
    std::array<NSUInteger, maxBufs> offsets{};
    for (uint32_t i = 0; i < _bufferCount; ++i) {
        if (_inline[i]) bindings.keepUpload(_buffers[i]);
        bufHandles[i] = bindings.bind(_buffers[i]);
        indices[i] = _bufferIndices[i];
        offsets[i] = _offsets[i];
    }
    std::vector<BorrowedResources::Handle<xMetalTexture>> readHandles;
    std::vector<BorrowedResources::Handle<xMetalTexture>> writeHandles;
    try {
        readHandles.reserve(_readTextures.count);
        for (xMetalTexture *tex in _readTextures) readHandles.push_back(bindings.bind(tex));
        writeHandles.reserve(_writeTextures.count);
        for (xMetalTexture *tex in _writeTextures) writeHandles.push_back(bindings.bind(tex));
    } catch (const std::bad_alloc &) {
        return nil;
    }
    const uint32_t count = _bufferCount;
    const MTLSize groups = _groups, threads = _threads;
    return ^id<xMetalRecordedWork>(NSArray *objects) {
        auto *reads = [NSMutableSet<xMetalTexture *> setWithCapacity:readHandles.size()];
        for (const auto &h : readHandles)
            if (auto *t = h(objects)) [reads addObject:t];
        auto *writes = [NSMutableSet<xMetalTexture *> setWithCapacity:writeHandles.size()];
        for (const auto &h : writeHandles)
            if (auto *t = h(objects)) [writes addObject:t];
        auto *work = [[xMetalIndirectComputeDispatch alloc] initWithState:state(objects)
                                                                   groups:groups
                                                                  threads:threads
                                                             readTextures:reads
                                                            writeTextures:writes];
        if (!work) return nil;
        for (uint32_t i = 0; i < count; ++i)
            [work bindBuffer:bufHandles[i](objects) offset:offsets[i] index:indices[i] upload:NO];
        return work;
    };
}
- (IOReturn)appendToBatch:(Session::Batch &)batch
{
    if (!_state || !_state.isIndirectCompute || !_state.indirectTemplate)
        return kIOReturnBadArgument;
    const auto &tpl = *_state.indirectTemplate;
    if (_bufferCount != tpl.buffers.size()) return kIOReturnBadArgument;

    auto findBuffer = [&](uint32_t metalIndex) -> int {
        for (uint32_t i = 0; i < _bufferCount; ++i)
            if (_bufferIndices[i] == metalIndex) return int(i);
        return -1;
    };
    auto failStage = [&](const char *stage, IOReturn code, uint32_t f0 = 0, uint32_t f1 = 0, uint32_t usage = 0) {
        logIndirectFailure(stage, code, _threads, uint32_t(tpl.buffers.size()),
                           uint32_t(tpl.samples.size()), uint32_t(tpl.storages.size()), f0, f1, usage);
        return code;
    };

    for (uint32_t i = 0; i < _bufferCount; ++i) {
        const auto &slot = tpl.buffers[i];
        xMetalBuffer *buf = _buffers[i];
        if (!buf || !buf.backing || _bufferIndices[i] != slot.index || _offsets[i] > buf.length)
            return failStage("buffer-slot", kIOReturnBadArgument);
        const uint64_t avail = (uint64_t(buf.length - _offsets[i])) & ~uint64_t(3);
        const uint64_t required = (uint64_t(slot.minimumBytes) + 3u) & ~uint64_t(3);
        if ((_offsets[i] & 3) || (_offsets[i] % slot.alignment) || avail < required)
            return failStage("buffer-range", kIOReturnBadArgument);
    }

    // Edge workgroups would diverge around the imageblock barrier. Preserve a
    // validated immutable extent for this dispatch, including deferred encodes.
    uint32_t imageblockExtent = 0;
    if (tpl.imageblockSampleLength) {
        const int i = findBuffer(tpl.extentBuffer);
        if (i < 0) return failStage("extent-slot", kIOReturnBadArgument);
        auto *source = _buffers[i].backing;
        if (batch.hasPendingWrite(source, _offsets[i], sizeof(imageblockExtent)))
            return kXMetalBatchSplitRequired;
        if (!batch.readBuildInput(source, _offsets[i], &imageblockExtent, sizeof(imageblockExtent)) ||
            (imageblockExtent & 0xffffu) != _groups.width * _threads.width ||
            (imageblockExtent >> 16) != _groups.height * _threads.height)
            return failStage("extent-grid", kIOReturnBadArgument);
    }

    // Check every argument block field for pending GPU writes BEFORE reading.
    // Returning kXMetalBatchSplitRequired lets executeMixed commit and retire
    // the preceding segment first so we never read stale argument bytes.
    auto checkArgField = [&](uint32_t bufIndex, uint32_t fieldOffset, int &slotOut, uint64_t &absOut) -> IOReturn {
        slotOut = findBuffer(bufIndex);
        if (slotOut < 0) return failStage("arg-slot", kIOReturnBadArgument);
        xMetalBuffer *buf = _buffers[slotOut];
        const NSUInteger base = _offsets[slotOut];
        if (base > buf.length || fieldOffset > buf.length - base ||
            sizeof(MTLResourceID) > buf.length - base - fieldOffset)
            return failStage("arg-bounds", kIOReturnBadArgument);
        absOut = uint64_t(base) + fieldOffset;
        if (batch.hasPendingWrite(buf.backing, absOut, sizeof(MTLResourceID)))
            return kXMetalBatchSplitRequired;
        return kIOReturnSuccess;
    };
    for (const auto &s : tpl.samples) {
        int slot = -1;
        uint64_t absOffset = 0;
        if (const auto status = checkArgField(s.buffer, s.offset, slot, absOffset)) return status;
    }
    for (const auto &st : tpl.storages) {
        int slot = -1;
        uint64_t absOffset = 0;
        if (const auto status = checkArgField(st.buffer, st.offset, slot, absOffset)) return status;
    }

    xMetalTexture *sampledTextures[air::IndirectComputeLayout::maxSamples]{};
    xMetalTexture *storageTextures[air::IndirectComputeLayout::maxStorages]{};
    std::vector<air::TextureFormat> storageFormats;
    try {
        storageFormats.resize(tpl.storages.size(), air::TextureFormat::Invalid);
    } catch (const std::bad_alloc &) {
        return kIOReturnNoMemory;
    }

    for (size_t i = 0; i < tpl.samples.size(); ++i) {
        const auto &slot = tpl.samples[i];
        int bufSlot = -1;
        uint64_t absOffset = 0;
        if (const auto status = checkArgField(slot.buffer, slot.offset, bufSlot, absOffset)) return status;
        MTLResourceID token{};
        if (!batch.readBuildInput(_buffers[bufSlot].backing, absOffset, &token, sizeof(token)))
            return failStage("snapshot-sample", kIOReturnBadArgument);
        auto tex = xMetalResolveArgumentTexture(_state.device, token, _readTextures, nil, true, false);
        if (!tex) return failStage("resolve-sample", kIOReturnBadArgument);
        const auto fmt = storageFormat(tex.pixelFormat);
        const uint32_t usage = shaderUsage(tex.usage);
        if (tex.device != _state.device || !tex.backing ||
            tex.storageMode == MTLStorageModeMemoryless || tex.isFramebufferOnly ||
            !(usage & 1u) || (usage & ~3u) ||
            tex.sampleCount != 1 || tex.mipmapLevelCount != 1 || tex.mipRoot ||
            fmt == air::TextureFormat::Invalid || fmt == air::TextureFormat::R16Uint ||
            air::unsignedColor(fmt) || !air::colorTexelBytes(fmt))
            return failStage("validate-sample", kIOReturnBadArgument, uint32_t(fmt), 0, usage);
        if (slot.dimension == air::TextureDimension::Tex1D) {
            if (tex.textureType != MTLTextureType1D || tex.height != 1 || tex.depth != 1 ||
                tex.arrayLength != 1 || tex.storageMode != MTLStorageModeShared)
                return failStage("sample-1d", kIOReturnBadArgument, uint32_t(fmt), 0, usage);
        } else if (slot.dimension == air::TextureDimension::Tex2D) {
            if (tex.textureType != MTLTextureType2D || tex.depth != 1 || tex.arrayLength != 1)
                return failStage("sample-2d", kIOReturnBadArgument, uint32_t(fmt), 0, usage);
            if (tex.storageMode == MTLStorageModePrivate) {
                if (tex.buffer || tex.bufferOffset ||
                    usage != 1u || (!tex.backing->privateLinearCube() &&
                    (!tex.allowGPUOptimizedContents || !air::renderableTexture(fmt))))
                    return failStage("sample-2d-private", kIOReturnBadArgument, uint32_t(fmt), 0, usage);
            } else if (tex.storageMode != MTLStorageModeShared) {
                return failStage("sample-2d-storage", kIOReturnBadArgument, uint32_t(fmt), 0, usage);
            }
        } else if (slot.dimension == air::TextureDimension::Tex3D) {
            if (tex.textureType != MTLTextureType3D || !tex.depth || tex.depth > 2048 ||
                tex.arrayLength != 1 || tex.storageMode != MTLStorageModeShared ||
                tex.buffer || tex.bufferOffset || usage != 1u)
                return failStage("sample-3d", kIOReturnBadArgument, uint32_t(fmt), 0, usage);
        } else {
            return failStage("sample-dim", kIOReturnUnsupported);
        }
        sampledTextures[i] = tex;
    }

    for (size_t i = 0; i < tpl.storages.size(); ++i) {
        const auto &slot = tpl.storages[i];
        int bufSlot = -1;
        uint64_t absOffset = 0;
        if (const auto status = checkArgField(slot.buffer, slot.offset, bufSlot, absOffset)) return status;
        MTLResourceID token{};
        if (!batch.readBuildInput(_buffers[bufSlot].backing, absOffset, &token, sizeof(token)))
            return failStage("snapshot-storage", kIOReturnBadArgument);
        auto tex = xMetalResolveArgumentTexture(_state.device, token, nil, _writeTextures, false, true);
        if (!tex) return failStage("resolve-storage", kIOReturnBadArgument);
        const auto fmt = storageFormat(tex.pixelFormat);
        const uint32_t usage = shaderUsage(tex.usage);
        if (tex.device != _state.device || !tex.backing ||
            tex.storageMode != MTLStorageModeShared || tex.isFramebufferOnly ||
            !(usage & 2u) || (usage & ~3u) ||
            tex.textureType != MTLTextureType2D || tex.depth != 1 || tex.arrayLength != 1 ||
            tex.sampleCount != 1 || tex.mipmapLevelCount != 1 || tex.mipRoot ||
            sampledSwizzle(tex.swizzle) != xmetal::a8xx::identitySwizzle ||
            (tex.buffer && !wholeBufferTexture(tex)) ||
            fmt == air::TextureFormat::Invalid || fmt == air::TextureFormat::R16Uint ||
            air::unsignedColor(fmt) || !air::colorTexelBytes(fmt) ||
            sm8850gpu::compute::texture_detail::imageFormat(fmt) == xmetal::a8xx::Format::Invalid)
            return failStage("validate-storage", kIOReturnBadArgument, uint32_t(fmt), 0, usage);
        for (uint32_t b = 0; b < _bufferCount; ++b)
            if (_buffers[b].backing == tex.backing)
                return failStage("alias-buf", kIOReturnBadArgument, uint32_t(fmt), 0, usage);
        for (size_t s = 0; s < tpl.samples.size(); ++s)
            if (sampledTextures[s].backing == tex.backing)
                return failStage("alias-sample", kIOReturnBadArgument, uint32_t(fmt), 0, usage);
        for (size_t prev = 0; prev < i; ++prev)
            if (storageTextures[prev].backing == tex.backing)
                return failStage("alias-storage", kIOReturnBadArgument, uint32_t(fmt), 0, usage);
        storageTextures[i] = tex;
        storageFormats[i] = fmt;
    }

    const std::array<uint32_t, 3> localSize{
        uint32_t(_threads.width), uint32_t(_threads.height), uint32_t(_threads.depth)
    };
    IOReturn variantErr = kIOReturnSuccess;
    LiveProgram variant = [_state indirectVariantForLocalSize:localSize
                                               storageFormats:storageFormats
                                                       status:&variantErr];
    if (!variant) return variantErr ?: kIOReturnUnsupported;
    _activeVariant = variant;

    std::array<NativeCompute::IndirectBufferView, air::IndirectComputeLayout::maxBuffers> bufViews{};
    for (uint32_t i = 0; i < _bufferCount; ++i) {
        const uint64_t avail = std::min<uint64_t>(
            uint64_t(_buffers[i].length - _offsets[i]) & ~uint64_t(3),
            uint64_t(0x3fffffffu) * 4ull);
        bufViews[i] = {_buffers[i].backing, _offsets[i], avail, _bufferIndices[i]};
    }

    std::array<NativeCompute::IndirectSampleView, air::IndirectComputeLayout::maxSamples> sampleViews{};
    for (size_t i = 0; i < tpl.samples.size(); ++i) {
        const auto &slot = tpl.samples[i];
        xMetalTexture *tex = sampledTextures[i];
        const bool isPrivate = tex.storageMode == MTLStorageModePrivate && !tex.backing->privateLinearCube();
        const bool isBufView = tex.buffer != nil && !wholeBufferTexture(tex);
        const uint32_t usage = (tex.buffer && wholeBufferTexture(tex)) ? 1u : shaderUsage(tex.usage);
        const uint32_t h = slot.dimension == air::TextureDimension::Tex1D ? 1u : uint32_t(tex.height);
        const uint32_t layers = slot.dimension == air::TextureDimension::Tex3D ? uint32_t(tex.depth) : 1u;
        NSUInteger off=slot.dimension == air::TextureDimension::Tex3D ? 0 : tex.bufferOffset, pitch=tex.bytesPerRow;
        if (tex.backing->privateLinearCube() && ![tex mip:0 offset:&off pitch:&pitch])
            return failStage("sample-face", kIOReturnBadArgument);
        sampleViews[i] = {
            tex.backing, storageFormat(tex.pixelFormat), slot.index, usage,
            uint32_t(tex.width), h, layers, off, pitch,
            isPrivate, isBufView, sampledSwizzle(tex.swizzle)
        };
    }

    std::array<NativeCompute::IndirectStorageView, air::IndirectComputeLayout::maxStorages> storageViews{};
    for (size_t i = 0; i < tpl.storages.size(); ++i) {
        const auto &slot = tpl.storages[i];
        xMetalTexture *tex = storageTextures[i];
        storageViews[i] = {
            tex.backing, storageFormats[i], slot.index, shaderUsage(tex.usage),
            uint32_t(tex.width), uint32_t(tex.height), uint64_t(tex.bufferOffset), tex.bytesPerRow
        };
    }

    NativeCompute::IndirectDispatch dispatch{};
    dispatch.buffers = bufViews.data();
    dispatch.bufferCount = _bufferCount;
    dispatch.samples = sampleViews.data();
    dispatch.sampleCount = uint32_t(tpl.samples.size());
    dispatch.storages = storageViews.data();
    dispatch.storageCount = uint32_t(tpl.storages.size());
    dispatch.groups[0] = uint32_t(_groups.width);
    dispatch.groups[1] = uint32_t(_groups.height);
    dispatch.groups[2] = uint32_t(_groups.depth);
    dispatch.threads[0] = localSize[0];
    dispatch.threads[1] = localSize[1];
    dispatch.threads[2] = localSize[2];

    dispatch.imageblockExtent = imageblockExtent;
    const auto status = NativeCompute::appendIndirect(batch, std::move(variant), dispatch);
    if (status) {
        failStage("append", status,
                  storageFormats.empty() ? 0u : uint32_t(storageFormats[0]),
                  storageFormats.size() > 1 ? uint32_t(storageFormats[1]) : 0u);
    }
    return status;
}
@end

static bool validGeneralSample(xMetalDevice *device,xMetalTexture *tex,
                               const air::GeneralComputeLayout::SampledSlot &slot)
{
    const auto fmt = sampledFormat(tex.pixelFormat);
    const uint32_t usage = shaderUsage(tex.usage);
    const bool isUnsigned = air::unsignedColor(fmt) || fmt == air::TextureFormat::R16Uint;
    if (tex.device != device || !tex.backing ||
        tex.storageMode == MTLStorageModeMemoryless || tex.isFramebufferOnly ||
        !(usage & 1u) || (usage & ~3u) || tex.sampleCount != 1 ||
        !tex.mipmapLevelCount || tex.mipmapLevelCount > 15 ||
        slot.depth!=air::sampledDepth(fmt) ||
        (slot.depth && (tex.storageMode!=MTLStorageModePrivate || tex.mipmapLevelCount!=1 || usage!=1)) ||
        (!slot.depth && !air::colorTexelBytes(fmt) && !xmetal::astcBlock(fmt)) ||
        slot.unsignedInteger != isUnsigned)
        return NO;
    if (slot.dimension == air::TextureDimension::Tex1D) {
        if (tex.textureType != MTLTextureType1D || tex.height != 1 || tex.depth != 1 ||
            tex.arrayLength != 1 || tex.mipmapLevelCount != 1 || tex.mipRoot ||
            tex.storageMode != MTLStorageModeShared)
            return NO;
    } else if (slot.dimension == air::TextureDimension::Tex2D && !slot.array) {
        if (tex.textureType != MTLTextureType2D || tex.depth != 1 || tex.arrayLength != 1)
            return NO;
        if (tex.storageMode == MTLStorageModePrivate && (tex.buffer || tex.bufferOffset))
            return NO;
    } else if (slot.dimension == air::TextureDimension::Tex2D && slot.array) {
        if (tex.textureType != MTLTextureType2DArray || tex.depth != 1 ||
            !tex.arrayLength || tex.arrayLength > 2048 ||
            (tex.mipmapLevelCount>1 ? (tex.mipRoot!=tex || tex.mipBase || usage!=1) : tex.mipRoot!=nil) ||
            (tex.storageMode != MTLStorageModeShared && !tex.backing->privateLinearCube()) || tex.buffer || tex.bufferOffset)
            return NO;
    } else if (slot.dimension == air::TextureDimension::Tex3D) {
        if (tex.textureType != MTLTextureType3D || !tex.depth || tex.depth > 2048 ||
            tex.arrayLength != 1 || tex.width>2048 || tex.height>2048 ||
            (tex.mipmapLevelCount>1 ? (tex.mipRoot!=tex || tex.mipBase || usage!=1) : tex.mipRoot!=nil) ||
            tex.storageMode != MTLStorageModeShared || tex.buffer || tex.bufferOffset)
            return NO;
    } else if (slot.dimension == air::TextureDimension::TexCube) {
        if (tex.textureType != (slot.array ? MTLTextureTypeCubeArray : MTLTextureTypeCube) ||
            tex.depth!=1 || tex.width!=tex.height || !tex.arrayLength ||
            tex.arrayLength>xmetal::a8xx::maxSampleLayers/xmetal::a8xx::cubeFaces ||
            (tex.mipmapLevelCount>1 ? (tex.mipRoot!=tex || tex.mipBase || usage!=1) : tex.mipRoot!=nil) ||
            (tex.storageMode!=MTLStorageModeShared && !tex.backing->privateLinearCube()) || tex.buffer || tex.bufferOffset)
            return NO;
    } else {
        return NO;
    }
    return true;
}

#include "System/Private420.inc"

static bool sharedSrgbTarget(xMetalTexture *tex)
{
    return tex.pixelFormat == MTLPixelFormatBGRA8Unorm_sRGB &&
        tex.storageMode == MTLStorageModeShared && tex.isIOSurfaceBacked &&
        !tex.parentTexture && !tex.isFramebufferOnly && !tex.buffer && !tex.bufferOffset &&
        tex.usage == (MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget);
}

static bool validGeneralStorage(xMetalDevice *device,xMetalTexture *tex,
                                const air::GeneralComputeLayout &layout,
                                const air::GeneralComputeLayout::StorageSlot &slot)
{
    const auto fmt = generalStorageFormat(tex);
    if ((fmt==air::TextureFormat::BGRA8Unorm_sRGB || fmt==air::TextureFormat::R32Float) &&
        tex.storageMode!=MTLStorageModePrivate && !sharedSrgbTarget(tex)) return NO;
    const uint32_t usage = shaderUsage(tex.usage);
    if (fmt == air::TextureFormat::RGBA32Uint &&
        (!tex.isIOSurfaceBacked || tex.parentTexture || tex.buffer || tex.bufferOffset || tex.mipRoot ||
         tex.storageMode != MTLStorageModeShared || usage != 2u || layout.dualMip ||
         !slot.unsignedInteger || slot.read || slot.layered() ||
         slot.dimension != air::TextureDimension::Tex2D || slot.argumentBuffer != UINT32_MAX))
        return false;
    const bool volume=slot.dimension==air::TextureDimension::Tex3D;
    const bool cube=slot.dimension==air::TextureDimension::TexCube;
    const bool privateMip=tex.mipRoot && tex.storageMode==MTLStorageModePrivate &&
        slot.dimension==air::TextureDimension::Tex2D && !slot.array && usage==3 &&
        fmt==air::TextureFormat::RGBA16Float && (tex.mipRoot.usage & MTLTextureUsageShaderWrite);
    const auto expected=volume ? MTLTextureType3D : cube ? MTLTextureTypeCube :
        slot.dimension==air::TextureDimension::Tex1D ? MTLTextureType1D :
        slot.array ? MTLTextureType2DArray : MTLTextureType2D;
    if (tex.device != device || !tex.backing ||
        tex.storageMode == MTLStorageModeMemoryless || tex.isFramebufferOnly ||
        !slot.validShape() || tex.textureType != expected ||
        (volume ? (!tex.depth || tex.depth>2048) : tex.depth!=1) ||
        (slot.array ? (!tex.arrayLength || tex.arrayLength>2048) : tex.arrayLength!=1) ||
        (cube && tex.width!=tex.height) ||
        (expected!=MTLTextureType2D && ((tex.storageMode!=MTLStorageModeShared && !tex.backing->privateLinearCube()) ||
                                       tex.buffer || tex.bufferOffset)) ||
        tex.sampleCount != 1 ||
        (layout.dualMip ? (tex.mipRoot!=tex || tex.mipmapLevelCount<2 || tex.mipmapLevelCount>15 || tex.buffer ||
                          tex.storageMode!=MTLStorageModeShared || usage!=3) :
                          (!privateMip && (tex.mipRoot || tex.mipmapLevelCount!=1))) ||
        !(usage & 2u) || (usage & ~3u) || (slot.read && !(usage & 1u)) ||
        sampledSwizzle(tex.swizzle) != xmetal::a8xx::identitySwizzle ||
        (tex.buffer && !wholeBufferTexture(tex)) ||
        !air::generalComputeStorageFormat(fmt) ||
        (slot.unsignedInteger != air::unsignedStorageFormat(fmt)) ||
        (tex.storageMode == MTLStorageModePrivate &&
         (tex.buffer || tex.bufferOffset || fmt == air::TextureFormat::R16Uint)))
        return NO;
    return true;
}

@interface xMetalGeneralComputeDispatch : NSObject <xMetalRecordedWork>
- (instancetype)initWithState:(xMetalComputePipelineState *)state groups:(MTLSize)groups
                      threads:(MTLSize)threads gridSize:(MTLSize)gridSize nonUniform:(BOOL)nonUniform
             threadgroupBytes:(const std::array<uint32_t, 31> &)tgBytes;
- (void)bindBuffer:(xMetalBuffer *)buffer offset:(NSUInteger)offset index:(uint32_t)index upload:(BOOL)upload;
- (void)bindSample:(xMetalTexture *)texture index:(uint32_t)index;
- (void)bindStorage:(xMetalTexture *)texture index:(uint32_t)index;
- (void)bindSampler:(xMetalSamplerState *)sampler index:(uint32_t)index;
- (void)allowReads:(NSSet<xMetalBuffer *> *)r writes:(NSSet<xMetalBuffer *> *)w
      textures:(NSSet<xMetalTexture *> *)reads outputs:(NSSet<xMetalTexture *> *)writes;
@end

@implementation xMetalGeneralComputeDispatch {
    std::shared_ptr<const air::GeneralComputeLayout> _recordLayout;
    NSSet<xMetalBuffer *> *_readTargets, *_writeTargets;
    NSSet<xMetalTexture *> *_sampleTargets, *_storageTargets;
    NSDictionary<NSNumber *,id<xMetalRecordedWork>> *_sparseSnapshots;
    xMetalComputePipelineState *_state;
    LiveProgram _activeVariant;
    uint32_t _bufferCount;
    uint32_t _bufferIndices[air::GeneralComputeLayout::maxBuffers];
    xMetalBuffer *_buffers[air::GeneralComputeLayout::maxBuffers];
    NSUInteger _bufferOffsets[air::GeneralComputeLayout::maxBuffers];
    bool _bufferInline[air::GeneralComputeLayout::maxBuffers];
    uint32_t _sampleCount;
    uint32_t _sampleIndices[air::GeneralComputeLayout::maxSamples];
    xMetalTexture *_samples[air::GeneralComputeLayout::maxSamples];
    uint32_t _storageCount;
    uint32_t _storageIndices[air::GeneralComputeLayout::maxStorages];
    xMetalTexture *_storages[air::GeneralComputeLayout::maxStorages];
    uint32_t _samplerCount;
    uint32_t _samplerIndices[air::GeneralComputeLayout::maxSamplers];
    xMetalSamplerState *_samplers[air::GeneralComputeLayout::maxSamplers];
    std::array<uint32_t, 31> _threadgroupBytes;
    MTLSize _groups, _threads, _gridSize;
    BOOL _nonUniform;
}
- (BOOL)maySplitBatch
{
    // A specialized variant can append pointer slots absent from the
    // recording template. Its table can depend on any bound buffer.
    return _bufferCount != 0;
}
- (void)setRecordLayout:(const std::shared_ptr<const air::GeneralComputeLayout> &)layout
{
    _recordLayout=layout;
}
- (instancetype)initWithState:(xMetalComputePipelineState *)state groups:(MTLSize)groups
                      threads:(MTLSize)threads gridSize:(MTLSize)gridSize nonUniform:(BOOL)nonUniform
             threadgroupBytes:(const std::array<uint32_t, 31> &)tgBytes
{
    if ((self = [super init])) {
        _state = state;
        _groups = groups;
        _threads = threads;
        _gridSize = gridSize;
        _nonUniform = nonUniform;
        _threadgroupBytes = tgBytes;
    }
    return self;
}
- (void)bindBuffer:(xMetalBuffer *)buffer offset:(NSUInteger)offset index:(uint32_t)index upload:(BOOL)upload
{
    if (_bufferCount >= air::GeneralComputeLayout::maxBuffers) return;
    const uint32_t slot = _bufferCount++;
    _bufferIndices[slot] = index;
    _buffers[slot] = buffer;
    _bufferOffsets[slot] = offset;
    _bufferInline[slot] = upload;
}
- (void)bindSample:(xMetalTexture *)texture index:(uint32_t)index
{
    if (_sampleCount >= air::GeneralComputeLayout::maxSamples) return;
    const uint32_t slot = _sampleCount++;
    _sampleIndices[slot] = index;
    _samples[slot] = texture;
}
- (void)bindStorage:(xMetalTexture *)texture index:(uint32_t)index
{
    if (_storageCount >= air::GeneralComputeLayout::maxStorages) return;
    const uint32_t slot = _storageCount++;
    _storageIndices[slot] = index;
    _storages[slot] = texture;
}
- (void)bindSampler:(xMetalSamplerState *)sampler index:(uint32_t)index
{
    if (_samplerCount >= air::GeneralComputeLayout::maxSamplers) return;
    const uint32_t slot = _samplerCount++;
    _samplerIndices[slot] = index;
    _samplers[slot] = sampler;
}
- (void)allowReads:(NSSet<xMetalBuffer *> *)r writes:(NSSet<xMetalBuffer *> *)w
      textures:(NSSet<xMetalTexture *> *)reads outputs:(NSSet<xMetalTexture *> *)writes
{
    _readTargets = [r copy];
    _writeTargets = [w copy];
    _sampleTargets = [reads copy];
    _storageTargets = [writes copy];
}
- (xMetalResolveWork)borrowResources:(BorrowedResources &)bindings
{
    constexpr uint32_t maxBufs = air::GeneralComputeLayout::maxBuffers;
    constexpr uint32_t maxSamples = air::GeneralComputeLayout::maxSamples;
    constexpr uint32_t maxStorages = air::GeneralComputeLayout::maxStorages;
    constexpr uint32_t maxSamplers = air::GeneralComputeLayout::maxSamplers;
    const auto *layout = _recordLayout ? _recordLayout.get() : _state.generalTemplate;
    if (!layout || (!_bufferCount && !_storageCount && !layout->imageblockSampleLength) || _bufferCount > maxBufs ||
        _sampleCount > maxSamples || _storageCount > maxStorages || _samplerCount > maxSamplers)
        return nil;
    const auto state = bindings.pipeline(_state);
    std::array<BorrowedResources::Handle<xMetalBuffer>, maxBufs> bufHandles{};
    std::array<uint32_t, maxBufs> bufIndices{};
    std::array<NSUInteger, maxBufs> bufOffsets{};
    for (uint32_t i = 0; i < _bufferCount; ++i) {
        if (_bufferInline[i]) bindings.keepUpload(_buffers[i]);
        bufHandles[i] = bindings.bind(_buffers[i]);
        bufIndices[i] = _bufferIndices[i];
        bufOffsets[i] = _bufferOffsets[i];
    }
    std::array<BorrowedResources::Handle<xMetalTexture>, maxSamples> sampleHandles{};
    std::array<uint32_t, maxSamples> sampleIndices{};
    for (uint32_t i = 0; i < _sampleCount; ++i) {
        if (_samples[i]) sampleHandles[i] = bindings.bind(_samples[i]);
        sampleIndices[i] = _sampleIndices[i];
    }
    std::array<BorrowedResources::Handle<xMetalTexture>, maxStorages> storageHandles{};
    std::array<uint32_t, maxStorages> storageIndices{};
    for (uint32_t i = 0; i < _storageCount; ++i) {
        if (_storages[i]) storageHandles[i] = bindings.bind(_storages[i]);
        storageIndices[i] = _storageIndices[i];
    }
    std::array<BorrowedResources::Handle<xMetalSamplerState>, maxSamplers> samplerHandles{};
    std::array<uint32_t, maxSamplers> samplerIndices{};
    for (uint32_t i = 0; i < _samplerCount; ++i) {
        samplerHandles[i] = bindings.descriptor(_samplers[i]);
        samplerIndices[i] = _samplerIndices[i];
    }
    std::vector<BorrowedResources::Handle<xMetalTexture>> sampled, stored;
    std::vector<BorrowedResources::Handle<xMetalBuffer>> reads, writes;
    try {
        for (xMetalTexture *tex in _sampleTargets) sampled.push_back(bindings.bind(tex));
        for (xMetalTexture *tex in _storageTargets) stored.push_back(bindings.bind(tex));
        for (xMetalBuffer *buf in _readTargets) reads.push_back(bindings.bind(buf));
        for (xMetalBuffer *buf in _writeTargets) writes.push_back(bindings.bind(buf));
    } catch (const std::bad_alloc &) { return nil; }
    const uint32_t bufCount = _bufferCount, sampleCount = _sampleCount;
    const uint32_t storageCount = _storageCount, samplerCount = _samplerCount;
    const auto tgBytes = _threadgroupBytes;
    const auto recordLayout = _recordLayout;
    const MTLSize groups = _groups, threads = _threads, gridSize = _gridSize;
    const BOOL nonUniform = _nonUniform;
    return ^id<xMetalRecordedWork>(NSArray *objects) {
        auto *work = [[xMetalGeneralComputeDispatch alloc] initWithState:state(objects)
                                                                  groups:groups
                                                                 threads:threads
                                                                gridSize:gridSize
                                                              nonUniform:nonUniform
                                                        threadgroupBytes:tgBytes];
        if (!work) return nil;
        work->_recordLayout=recordLayout;
        if (!reads.empty() || !writes.empty() || !sampled.empty() || !stored.empty()) {
            auto *textures = [NSMutableSet<xMetalTexture *> set], *outputs = [NSMutableSet<xMetalTexture *> set];
            for (const auto &h : stored) if (auto *tex = h(objects)) [outputs addObject:tex];
            for (const auto &h : sampled) if (auto *tex = h(objects)) [textures addObject:tex];
            auto *r = [NSMutableSet<xMetalBuffer *> set], *w = [NSMutableSet<xMetalBuffer *> set];
            for (const auto &h : reads) if (auto *buf = h(objects)) [r addObject:buf];
            for (const auto &h : writes) if (auto *buf = h(objects)) [w addObject:buf];
            [work allowReads:r writes:w textures:textures outputs:outputs];
        }
        for (uint32_t i = 0; i < bufCount; ++i)
            [work bindBuffer:bufHandles[i](objects) offset:bufOffsets[i] index:bufIndices[i] upload:NO];
        for (uint32_t i = 0; i < sampleCount; ++i)
            [work bindSample:sampleHandles[i](objects) index:sampleIndices[i]];
        for (uint32_t i = 0; i < storageCount; ++i)
            [work bindStorage:storageHandles[i](objects) index:storageIndices[i]];
        for (uint32_t i = 0; i < samplerCount; ++i)
            [work bindSampler:samplerHandles[i](objects) index:samplerIndices[i]];
        return work;
    };
}
- (IOReturn)appendToBatch:(Session::Batch &)batch
{
    const auto *tpl = _recordLayout ? _recordLayout.get() : (_state ? _state.generalTemplate : nullptr);
    if (!tpl || _bufferCount != std::count_if(tpl->buffers.begin(),tpl->buffers.end(),
        [](const auto &b) { return b.argumentBuffer==UINT32_MAX; }) || _sampleCount != tpl->samples.size() ||
        _storageCount != tpl->storages.size() || _samplerCount != tpl->boundSamplerCount())
        return kIOReturnBadArgument;

    auto failStage = [&](const char *stage, IOReturn code, uint32_t fmt0 = 0) {
        logGeneralFailure(stage, code, _threads, _bufferCount, tpl->sampleCount(), _storageCount,
                          _samplerCount, fmt0, _nonUniform);
        return code;
    };

    std::array<air::TextureFormat, 128> imageFormats{};
    imageFormats.fill(air::TextureFormat::Invalid);
    std::array<NativeCompute::GeneralBufferView, air::GeneralComputeLayout::maxBuffers> bufViews{};
    for (uint32_t i = 0; i < _bufferCount; ++i) {
        xMetalBuffer *buf = _buffers[i];
        if (!buf || !buf.backing || _bufferOffsets[i] > buf.length)
            return failStage("buffer-slot", kIOReturnBadArgument);
        const uint64_t avail = std::min<uint64_t>(
            uint64_t(buf.length - _bufferOffsets[i]) & ~uint64_t(3),
            uint64_t(0x3fffffffu) * 4ull);
        bufViews[i] = {buf.backing, _bufferOffsets[i], avail, _bufferIndices[i]};
    }

    // Select the storage format from the same checked snapshot used for PM4.
    // A child holding an image ID is read-only, even for a write-only image.
    size_t resolvedViews=_bufferCount;
    static_assert(sizeof(MTLResourceID)==sizeof(MTLGPUAddress));
    auto readTokens=[&](uint32_t parent,uint32_t offset,void *tokens,uint32_t count=1) -> IOReturn {
        const auto bytes=sizeof(MTLResourceID)*count;
        size_t j=0;
        while (j<resolvedViews && bufViews[j].index!=parent) ++j;
        if (j==resolvedViews || !bufViews[j].backing || offset>bufViews[j].bytes ||
            bytes>bufViews[j].bytes-offset)
            return failStage("argument-resource-table",kIOReturnBadArgument);
        const auto &table=bufViews[j];
        const auto at=table.offset+offset;
        if (batch.hasPendingWrite(table.backing,at,bytes)) return kXMetalBatchSplitRequired;
        if (tokens && !batch.readBuildInput(table.backing,at,tokens,bytes))
            return failStage("argument-resource-read",kIOReturnBadArgument);
        return kIOReturnSuccess;
    };
    NSMutableDictionary<NSNumber *,id<xMetalRecordedWork>> *sparse=nil;
    auto argumentTexture=[&](MTLResourceID token,bool read,bool write,xMetalTexture *__strong &tex) -> IOReturn {
        if (tex) return failStage("duplicate-argument-texture",kIOReturnBadArgument);
        tex=xMetalResolveArgumentTexture(_state.device,token,_sampleTargets,_storageTargets,read,write);
        if (!tex && read && !write) {
            if (!sparse) sparse=[NSMutableDictionary dictionary];
            tex=xMetalSparseArgument(_state.device,token,sparse);
        }
        return tex ? kIOReturnSuccess : failStage("argument-texture-residency",kIOReturnBadArgument);
    };
    // Template children are read-only descriptors. They precede any
    // compiled pointer ranges and can themselves supply storage formats.
    // Resolve each address exactly once, in parent-before-child order.
    if (tpl->buffers.size()>bufViews.size()) return failStage("child-limit",kIOReturnBadArgument);
    for (;resolvedViews<tpl->buffers.size();++resolvedViews) {
        const auto &child=tpl->buffers[resolvedViews];
        if (child.slot!=resolvedViews || child.argumentBuffer==UINT32_MAX || !tpl->validBufferSource(child) ||
            child.pointerCount || child.constantBuffer || !child.read || child.write)
            return failStage("child-slot",kIOReturnBadArgument);
        MTLGPUAddress address{};
        if (auto rc=readTokens(child.argumentBuffer,child.argumentOffset,&address)) return rc;
        NSUInteger delta=0;
        auto *view=xMetalResolveArgumentAddress(_state.device,address,child.minimumBytes,
                                                child.alignment,_readTargets,_writeTargets,true,false,&delta);
        if (!view) return failStage("child-residency",kIOReturnBadArgument);
        bufViews[resolvedViews]={view.backing,delta,
            std::min<uint64_t>((view.length-delta)&~3ull,0xfffffffcull),child.index};
    }
    xMetalTexture *destinations[air::GeneralComputeLayout::maxStorages]{};
    for (uint32_t i = 0; i < _storageCount; ++i) {
        const auto &slot = tpl->storages[i];
        xMetalTexture *tex = _storages[i];
        if (slot.argumentBuffer!=UINT32_MAX) {
            if (!tpl->validStorageSource(slot)) return failStage("argument-storage",kIOReturnBadArgument);
            MTLResourceID token{};
            if (auto rc=readTokens(slot.argumentBuffer,slot.argumentOffset,&token)) return rc;
            if (auto rc=argumentTexture(token,slot.read,true,tex)) return rc;
            if (!validGeneralStorage(_state.device,tex,*tpl,slot))
                return failStage("argument-storage-format",kIOReturnBadArgument);
        }
        destinations[i]=tex;
        if (!tex || _storageIndices[i] != slot.index || slot.index >= imageFormats.size())
            return failStage("storage-slot", kIOReturnBadArgument);
        const auto fmt = generalStorageFormat(tex);
        if (!air::generalComputeStorageFormat(fmt))
            return failStage("storage-format", kIOReturnBadArgument, uint32_t(fmt));
        imageFormats[slot.index] = fmt;
    }

    const std::array<uint32_t, 3> localSize{
        uint32_t(_threads.width), uint32_t(_threads.height), uint32_t(_threads.depth)
    };
    IOReturn variantErr = kIOReturnSuccess;
    LiveProgram variant = [_state generalVariantForLocalSize:localSize
                                              storageFormats:imageFormats
                                            threadgroupBytes:_threadgroupBytes
                                              nonUniformGrid:_nonUniform
                                                      layout:*tpl
                                                      status:&variantErr];
    if (!variant) return variantErr ?: kIOReturnUnsupported;
    _activeVariant = variant;

    // Resolve at batch expansion, including tables last written by a GPU
    // producer. No mutable application table supplies a raw GPU load address.
    const auto &compiled = variant->primary->generalCompute().buffers;
    std::vector<NativeCompute::GeneralBufferView> targets;
    std::vector<MTLGPUAddress> addresses;
    // A private table needs a GPU readback. One command page can describe
    // this many full data pages; longer arrays continue in the next chunk.
    constexpr size_t pagesPerIB=sm8850gpu::blit::pageBytes/(sm8850gpu::blit::wordsPerCopy*sizeof(uint32_t));
    constexpr size_t addressesPerIB=pagesPerIB*sm8850gpu::blit::pageBytes/sizeof(MTLGPUAddress);
    static_assert(addressesPerIB>0);
    const auto maxRecords=_state.device.maxBufferLength/sizeof(air::GeneralComputeLayout::PointerRecord);
    for (size_t i = resolvedViews; i < compiled.size(); ++i) {
        const auto &field = compiled[i];
        if (field.pointerCount>maxRecords ||
            field.targetCount()>air::GeneralComputeLayout::maxPointerTargets-targets.size())
            return failStage("pointer-budget",kIOReturnBadArgument);
        uint32_t j=0;
        while (j<i && bufViews[j].index!=field.argumentBuffer) ++j;
        if (j==i) return failStage("pointer-table",kIOReturnBadArgument);
        bufViews[i].index=field.index;
        // Copy the source view before growing targets. A nested field first
        // snapshots every parent, then packs its leaves in row-major order.
        auto resolve=[&](NativeCompute::GeneralBufferView table,uint32_t offset,
                         uint32_t n,bool parent) -> IOReturn {
            const size_t step=field.rows.recordStride ? field.rows.recordStride/sizeof(MTLGPUAddress) : 1;
            const size_t span=((n-1)*step+1)*sizeof(MTLGPUAddress);
            if (!table.backing || offset>table.bytes || span>table.bytes-offset)
                return failStage("pointer-table",kIOReturnBadArgument);
            const auto at=table.offset+offset;
            if (batch.hasPendingWrite(table.backing,at,span)) return kXMetalBatchSplitRequired;
            const bool write=!parent && field.write;
            const bool read=!write || (variant->primary->binary().buffers_read & (1u<<i));
            const auto bytes=parent ? field.rows.bytes : field.minimumBytes;
            const auto alignment=parent ? field.rows.alignment : field.alignment;
            MTLGPUAddress single=0;
            // Snapshot contiguous runs of rows even for private tables. Only
            // the reflected address word is ever resolved as a buffer.
            const size_t perChunk=1+(addressesPerIB-1)/step;
            const auto words=(std::min<size_t>(n,perChunk)-1)*step+1;
            if (words>1 && addresses.size()<words) {
                try { addresses.resize(words); }
                catch (const std::bad_alloc &) { return failStage("pointer-table",kIOReturnNoMemory); }
            }
            auto *snapshot=words==1 ? &single : addresses.data();
            for (size_t first=0;first<n;first+=perChunk) {
                const size_t chunk=std::min<size_t>(n-first,perChunk);
                if (!batch.readBuildInput(table.backing,at+first*step*sizeof(MTLGPUAddress),
                                          snapshot,((chunk-1)*step+1)*sizeof(MTLGPUAddress)))
                    return failStage("pointer-read",kIOReturnBadArgument);
                for (size_t k=0;k<chunk;++k) {
                    NSUInteger delta=0;
                    auto *match=xMetalResolveArgumentAddress(_state.device,snapshot[k*step],bytes,alignment,
                                                            _readTargets,_writeTargets,read,write,&delta);
                    if (!match) return failStage("pointer-residency",kIOReturnBadArgument);
                    NativeCompute::GeneralBufferView v{match.backing,delta,
                        std::min<uint64_t>((match.length-delta)&~3ull,0xfffffffcull),field.index};
                    if (field.pointerCount) {
                        try { targets.push_back(v); }
                        catch (const std::bad_alloc &) { return failStage("pointer-table",kIOReturnNoMemory); }
                    } else bufViews[i]=v;
                }
            }
            return kIOReturnSuccess;
        };
        if (const auto rows=field.rows.count) {
            const size_t start=targets.size();
            if (auto rc=resolve(bufViews[j],field.argumentOffset,rows,true)) return rc;
            for (uint32_t r=0;r<rows;++r)
                if (auto rc=resolve(targets[start+r],field.rows.fieldOffset,field.pointerCount/rows,false))
                    return rc;
        } else {
            const auto n=field.pointerCount ? field.pointerCount : 1u;
            if (auto rc=resolve(bufViews[j],field.argumentOffset,n,false)) return rc;
        }
    }

    // Expand each argument field after its producers have retired. The
    // compiled layout also contains any hidden sparse residency masks.
    const auto &compiledSamples=variant->primary->generalCompute();
    const auto sampleCount=compiledSamples.sampleCount();
    const bool mirrored=compiledSamples.mirroredSamples();
    const bool filteredFeedback=std::any_of(compiledSamples.samples.begin(),compiledSamples.samples.end(),
        [](const auto &s) { return s.sparseSource!=UINT32_MAX && s.sampleAccess; }) ||
        (mirrored &&
         std::any_of(tpl->sampleSpans.begin(),tpl->sampleSpans.end(),[](const auto &s) { return s.sampleAccess; }));
    if (filteredFeedback)
        for (const auto &s:compiledSamples.samplers)
            if (s.inlineBound && s.inlineSampler.bicubic)
                return failStage("sparse-inline-filter",kIOReturnUnsupported);
    if (compiledSamples.orderedSampleViews() || compiledSamples.samplerRange) {
        sm8850gpu::compute::GeneralComputeCapacity capacity{};
        if (!tpl->validSampleTable(_samplerCount,true) ||
            !sm8850gpu::compute::generalComputeCapacity(*variant->primary,capacity) ||
            uint64_t(capacity.descriptorWords)*sizeof(uint32_t)>_state.device.maxBufferLength)
            return failStage("sample-budget",kIOReturnBadArgument);
        // A write anywhere in the table requires a split before any
        // partial readbacks or ID resolution, including the very last ID.
        for (const auto &r:tpl->sampleSpans)
            if (auto rc=readTokens(r.argumentBuffer,r.argumentOffset,nullptr,r.count)) return rc;
        for (const auto &r:compiledSamples.samplerSpans)
            if (auto rc=readTokens(r.argumentBuffer,r.argumentOffset,nullptr,r.count)) return rc;
    }
    std::vector<NativeCompute::GeneralSampleView> sampleViews;
    std::vector<xMetalTexture *> sources;
    std::vector<MTLResourceID> sampleIDs;
    std::map<uint64_t,uint32_t> resolved;
    struct FeedbackView {
        __unsafe_unretained xMetalTexture *source=nil;
        uint32_t index=0;
        air::TextureDimension dimension=air::TextureDimension::Tex2D;
        bool array=false;
    };
    std::array<FeedbackView,64> feedbackViews{};
    try {
        if (mirrored) sources.resize(compiledSamples.sampleSourceCount());
        else if (sampleCount>_sampleCount && !tpl->sampleRange) sources.resize(_sampleCount);
        sampleViews.resize(sampleCount);
        sampleIDs.resize(std::min<size_t>(sampleCount,addressesPerIB));
    } catch (const std::bad_alloc &) { return failStage("sample-views",kIOReturnNoMemory); }
    uint32_t first=0,end=0,span=0;
    for (uint32_t i=0;i<sampleCount;++i) {
        const auto slot=compiledSamples.sampleAt(i);
        xMetalTexture *tex=i<_sampleCount ? _samples[i] : nil;
        FeedbackView *feedback=nullptr;
        xMetalTexture *feedbackSource=nil;
        if (slot.sparseSource!=UINT32_MAX) {
            if (i<_sampleCount || slot.sparseSource>=sources.size() || !compiledSamples.validSampleSource(slot))
                return failStage("sparse-source",kIOReturnBadArgument);
            feedbackSource=sources[slot.sparseSource];
            if (mirrored && feedbackSource) {
                // Reuse the view of this immutable feedback snapshot for
                // repeated source IDs, while preserving every reflected key.
                const auto address=reinterpret_cast<uintptr_t>((__bridge void *)feedbackSource);
                feedback=&feedbackViews[(address>>4)%feedbackViews.size()];
                if (feedback->source==feedbackSource && feedback->dimension==slot.dimension &&
                    feedback->array==slot.array) {
                    sampleViews[i]=sampleViews[feedback->index];
                    sampleViews[i].index=slot.index;
                    continue;
                }
            }
            tex=xMetalSparseFeedback(feedbackSource);
            if (!tex || !validGeneralSample(_state.device,tex,slot))
                return failStage("sparse-mask",kIOReturnBadArgument);
        }
        if (i<_sampleCount && _sampleIndices[i]!=slot.index)
            return failStage("sample-slot",kIOReturnBadArgument);
        if (slot.argumentBuffer!=UINT32_MAX) {
            if (i<_sampleCount && !tpl->validSampleSource(slot))
                return failStage("argument-sample",kIOReturnBadArgument);
            if (i>=end) {
                first=i;
                end=i+1;
                if (tpl->sampleRange) {
                    // A following field can belong to a different argument
                    // buffer, or have constants or pointers in between.
                    while (span<tpl->sampleSpans.size() &&
                           i>=tpl->sampleSpans[span].slot+tpl->sampleSpans[span].count) ++span;
                    if (span>=tpl->sampleSpans.size()) return failStage("sample-span",kIOReturnBadArgument);
                    const auto &r=tpl->sampleSpans[span];
                    end=std::min<uint32_t>(r.slot+r.count,i+uint32_t(sampleIDs.size()));
                } else if (tpl->bindlessReads()) while (end<compiledSamples.samples.size()) {
                    const auto &next=compiledSamples.samples[end];
                    if (next.argumentBuffer!=slot.argumentBuffer ||
                        next.argumentOffset!=slot.argumentOffset+(end-i)*sizeof(MTLResourceID)) break;
                    ++end;
                }
                if (auto rc=readTokens(slot.argumentBuffer,slot.argumentOffset,sampleIDs.data(),end-i))
                    return rc;
            }
            const auto token=sampleIDs[i-first];
            if (tpl->sampleRange) {
                if (tex) return failStage("duplicate-argument-texture",kIOReturnBadArgument);
                // Repeated IDs share a validated view, never a descriptor
                // index. Do not carry this cache between dispatches.
                auto it=resolved.find(token._impl);
                if (it!=resolved.end()) {
                    const auto prior=tpl->sampleAt(it->second);
                    if (prior.dimension!=slot.dimension || prior.array!=slot.array ||
                        prior.unsignedInteger!=slot.unsignedInteger || prior.depth!=slot.depth)
                        return failStage("sample-id-shape",kIOReturnBadArgument);
                    if (i<sources.size()) sources[i]=sources[it->second];
                    sampleViews[i]=sampleViews[it->second];
                    sampleViews[i].index=slot.index;
                    continue;
                }
            }
            if (auto rc=argumentTexture(token,true,false,tex)) return rc;
            if (!validGeneralSample(_state.device,tex,slot))
                return failStage("argument-texture-format",kIOReturnBadArgument);
            if (tpl->sampleRange) {
                try { resolved.emplace(token._impl,i); }
                catch (const std::bad_alloc &) { return failStage("sample-id",kIOReturnNoMemory); }
            }
        }
        if (!tex || !tex.backing)
            return failStage("sample-slot", kIOReturnBadArgument);
        if (i<sources.size()) sources[i]=tex;
        const bool isPrivate = tex.storageMode == MTLStorageModePrivate && !tex.backing->privateLinearCube();
        const bool isBufView = tex.buffer != nil && !wholeBufferTexture(tex);
        const uint32_t usage = (tex.buffer && wholeBufferTexture(tex)) ? 1u : shaderUsage(tex.usage);
        const uint32_t h = slot.dimension == air::TextureDimension::Tex1D ? 1u : uint32_t(tex.height);
        const uint32_t layers = slot.dimension == air::TextureDimension::Tex3D ? uint32_t(tex.depth) :
                                uint32_t(textureSlices(tex.textureType,tex.arrayLength));
        air::MipChain chain{};
        uint64_t off = 0;
        NSUInteger mipOff = 0, mipPitch = tex.bytesPerRow;
        if (tex.mipRoot) {
            chain = {uint16_t(tex.mipRoot.width), uint16_t(tex.mipRoot.height),
                     uint8_t(tex.mipRoot.mipmapLevelCount), uint8_t(tex.mipBase),
                     isPrivate && !tex.allowGPUOptimizedContents};
            off = 0;
        } else if (isPrivate) {
            chain.uncompressedPrivate = !tex.allowGPUOptimizedContents;
            off = 0;
        } else {
            if (![tex mip:0 offset:&mipOff pitch:&mipPitch])
                return failStage("sample-mip", kIOReturnBadArgument);
            off = uint64_t(mipOff);
        }
        sampleViews[i] = {
            tex.backing, sampledFormat(tex.pixelFormat), slot.index, usage,
            uint32_t(tex.width), h, uint32_t(tex.mipmapLevelCount), layers,
            off, mipPitch, isPrivate, isBufView, chain, sampledSwizzle(tex.swizzle)
        };
        if (feedback) *feedback={feedbackSource,i,slot.dimension,slot.array};
    }

    std::array<NativeCompute::GeneralStorageView, air::GeneralComputeLayout::maxStorages> storageViews{};
    for (uint32_t i = 0; i < _storageCount; ++i) {
        const auto &slot = tpl->storages[i];
        xMetalTexture *tex = destinations[i];
        if (!tex || !tex.backing || _storageIndices[i] != slot.index)
            return failStage("storage-slot", kIOReturnBadArgument);
        const bool isPrivate = tex.storageMode == MTLStorageModePrivate && !tex.backing->privateLinearCube();
        NSUInteger mipOff = 0, mipPitch = tex.bytesPerRow;
        if (!isPrivate && ![tex mip:0 offset:&mipOff pitch:&mipPitch])
            return failStage("storage-mip", kIOReturnBadArgument);
        // Ordinary storage operations address level zero relative to the bound view.
        air::MipChain chain{};
        if (isPrivate && tex.mipRoot)
            chain={uint16_t(tex.mipRoot.width),uint16_t(tex.mipRoot.height),
                   uint8_t(tex.mipRoot.mipmapLevelCount),uint8_t(tex.mipBase)};
        else if (isPrivate) chain.uncompressedPrivate = !tex.allowGPUOptimizedContents;
        storageViews[i] = {
            tex.backing, imageFormats[slot.index], slot.index, shaderUsage(tex.usage),
            uint32_t(tex.width), uint32_t(tex.height),
            isPrivate ? 0ull : uint64_t(mipOff), mipPitch,
            isPrivate, chain,
            slot.dimension==air::TextureDimension::Tex3D ? uint32_t(tex.depth) :
                uint32_t(textureSlices(tex.textureType,tex.arrayLength)),
            chain.levels ? 1u : uint32_t(tex.mipmapLevelCount)
        };
    }

    std::vector<NativeCompute::GeneralSamplerView> samplerViews;
    try {
        samplerViews.resize(tpl->dispatchedSamplerCount());
        // Each active span has already been checked against its own root
        // buffer. Snapshot IDs in bounded chunks, including private tables.
        // Reuse decoded states only within this dispatch and device.
        if (compiledSamples.samplerRange) {
            resolved.clear();
            sampleIDs.resize(std::min<size_t>(samplerViews.size(),addressesPerIB));
            // The compiler inserts inline states before the first span,
            // possibly moving an otherwise short table past the prefix.
            // Snapshot each contiguous run once, including private tables.
            const auto &spans=compiledSamples.samplerSpans;
            const auto shift=compiledSamples.samplers.size()-compiledSamples.boundSamplerCount();
            for (size_t k=0;k<spans.size();) {
                auto r=spans[k++];
                // Coalesce physically adjacent fields only after validating
                // each source interval and the shader's per-field bounds.
                while (k<spans.size() && spans[k].argumentBuffer==r.argumentBuffer &&
                       spans[k].argumentOffset==r.argumentOffset+8*r.count)
                    r.count+=spans[k++].count;
                if (r.slot<shift || r.slot-shift>samplerViews.size() ||
                    r.count>samplerViews.size()-(r.slot-shift))
                    return failStage("sampler-span",kIOReturnBadArgument);
                r.slot-=uint32_t(shift);
                for (uint32_t at=0;at<r.count;) {
                    const auto n=std::min<uint32_t>(r.count-at,uint32_t(sampleIDs.size()));
                    if (auto rc=readTokens(r.argumentBuffer,r.argumentOffset+8*at,sampleIDs.data(),n)) return rc;
                    for (uint32_t j=0;j<n;++j) {
                        const auto i=r.slot+at+j;
                        auto &dst=samplerViews[i].sampler;
                        const auto token=sampleIDs[j];
                        const auto [it,added]=resolved.emplace(token._impl,i);
                        if (added) {
                            id state=xMetalResolveResourceID(_state.device,token);
                            if (object_getClass(state)!=xMetalSamplerState.class ||
                                ![(xMetalSamplerState *)state supportArgumentBuffers] ||
                                !fragmentSampler(_state.device,state,0,dst))
                                return failStage("argument-sampler",kIOReturnBadArgument);
                            if (filteredFeedback && !validSparseSampler(dst))
                                return failStage("sparse-filter",kIOReturnUnsupported);
                        } else dst=samplerViews[it->second].sampler;
                        dst.index=i<tpl->samplers.size() ? tpl->samplers[i].index : i;
                    }
                    at+=n;
                }
            }
        }
    } catch (const std::bad_alloc &) { return failStage("sampler-allocation",kIOReturnNoMemory); }
    for (uint32_t i = 0; i < _samplerCount; ++i) {
        auto *state=_samplers[i];
        const auto slot=std::find_if(tpl->samplers.begin(),tpl->samplers.end(),[&](const auto &s) {
            return !s.inlineBound && s.index==_samplerIndices[i];
        });
        if (slot==tpl->samplers.end() || !tpl->validSamplerSource(*slot))
            return failStage("sampler-slot",kIOReturnBadArgument);
        if (compiledSamples.samplerRange && slot->slot!=i) return failStage("sampler-order",kIOReturnBadArgument);
        if (slot->argumentBuffer!=UINT32_MAX) {
            if (compiledSamples.samplerRange) {
                if (state) return failStage("duplicate-argument-sampler",kIOReturnBadArgument);
                continue;
            }
            MTLResourceID token{};
            if (auto rc=readTokens(slot->argumentBuffer,slot->argumentOffset,&token)) return rc;
            id obj=xMetalResolveResourceID(_state.device,token);
            if (state || object_getClass(obj)!=xMetalSamplerState.class ||
                ![(xMetalSamplerState *)obj supportArgumentBuffers])
                return failStage("argument-sampler",kIOReturnBadArgument);
            state=obj;
        }
        const auto local=slot->argumentBuffer!=UINT32_MAX ? 0u : slot->index;
        if (!state || !fragmentSampler(_state.device,state,local,samplerViews[i].sampler))
            return failStage("sampler",kIOReturnBadArgument);
        samplerViews[i].sampler.index=slot->index;
        if (filteredFeedback && !validSparseSampler(samplerViews[i].sampler))
            return failStage("sparse-filter",kIOReturnUnsupported);
    }

    NativeCompute::GeneralDispatch dispatch{};
    dispatch.buffers = bufViews.data();
    dispatch.bufferCount = uint32_t(compiled.size());
    dispatch.pointerTargets=targets.data();
    dispatch.pointerCount=uint32_t(targets.size());
    dispatch.samples = sampleViews.data();
    dispatch.sampleCount = sampleCount;
    dispatch.storages = storageViews.data();
    dispatch.storageCount = _storageCount;
    dispatch.samplers = samplerViews.data();
    dispatch.samplerCount = uint32_t(samplerViews.size());
    dispatch.groups[0] = uint32_t(_groups.width);
    dispatch.groups[1] = uint32_t(_groups.height);
    dispatch.groups[2] = uint32_t(_groups.depth);
    dispatch.threads[0] = localSize[0];
    dispatch.threads[1] = localSize[1];
    dispatch.threads[2] = localSize[2];
    if (_nonUniform) {
        dispatch.gridSize[0] = uint32_t(_gridSize.width);
        dispatch.gridSize[1] = uint32_t(_gridSize.height);
        dispatch.gridSize[2] = uint32_t(_gridSize.depth);
    }

    if (sparse.count) {
        // Do not enqueue copies until all table reads and split decisions
        // have completed. Duplicate IDs share a snapshot only in this
        // dispatch. Every physical page owner is checked at capture time.
        if (compiledSamples.dualMip) return failStage("sparse-dual-mip",kIOReturnUnsupported);
        _sparseSnapshots=sparse;
        batch.encoderBoundary();
        @synchronized (_state.device) {
            for (NSNumber *key in sparse)
                if (auto rc=[sparse[key] appendToBatch:batch]) return failStage("sparse-argument",rc);
        }
        batch.encoderBoundary();
    }
    auto status = NativeCompute::appendGeneral(batch, std::move(variant), dispatch, std::move(sampleViews));
    for (uint32_t i=0; !status && i<_storageCount; ++i) {
        if (storageViews[i].format==air::TextureFormat::Private420Working)
            status=resolvePrivate420(batch,destinations[i]);
    }
    if (status && status!=kXMetalBatchSplitRequired) {
        failStage("append", status, _storageCount ? uint32_t(imageFormats[tpl->storages[0].index]) : 0u);
    }
    return status;
}
@end

@interface xMetalComputeCommandEncoder ()
- (instancetype)initWithBuffer:(xMetalCommandBuffer *)command;
@end

@implementation xMetalCommandBuffer (NativeCompute)
- (xMetalComputeCommandEncoder *)computeCommandEncoderWithDescriptor:(MTLComputePassDescriptor *)descriptor
{
    auto defaults = [MTLComputePassDescriptor computePassDescriptor];
    if (defaults.dispatchType != MTLDispatchTypeSerial || !defaultPass(descriptor, defaults)) return nil;
    return [self computeCommandEncoder];
}
- (xMetalComputeCommandEncoder *)computeCommandEncoderWithDispatchType:(MTLDispatchType)type
{
    // MTLCommandBuffer.h explicitly defines this overload as equivalent
    // to computeCommandEncoder on devices without concurrent encoders.
    if (type != MTLDispatchTypeSerial && type != MTLDispatchTypeConcurrent) return nil;
    return [self computeCommandEncoder];
}
- (xMetalComputeCommandEncoder *)computeCommandEncoder
{
    return [[xMetalComputeCommandEncoder alloc] initWithBuffer:self];
}
@end

@implementation xMetalComputeCommandEncoder {
    uint64_t _traceID;
    NSMutableArray<NSString *> *_debugGroups;
    NSString *_signpost;
    xMetalCommandBuffer *_owner;
    xMetalComputePipelineState *_state;
    xMetalBuffer *_buffers[maxBufferSlots];
    id _tables[maxBufferSlots];
    NSUInteger _offsets[maxBufferSlots];
    bool _inline[maxBufferSlots];
    xMetalTexture *_textures[maxTextureSlots];
    xMetalSamplerState *_samplers[16];
    NSMutableSet<xMetalBuffer *> *_readBuffers, *_writeBuffers;
    NSMutableSet<xMetalTexture *> *_readTextures;
    NSMutableSet<xMetalTexture *> *_writeTextures;
    NSUInteger _threadgroupMemory[maxBufferSlots], _dynamicBytes;
    MTLSize _imageblock;
    MTLRegion _stageRegion;
    xMetalBuffer *_stageIndirect;
    NSUInteger _stageIndirectOffset;
}
- (instancetype)initWithBuffer:(xMetalCommandBuffer *)command
{
    if (!command) return nil;
#if defined(XMETAL_DRIVER_BUNDLE)
    if ((self = [super initWithCommandBuffer:command])) {
#else
    if ((self = [super init])) {
#endif
        _traceID = xMetalNextTraceObjectID();
        [command beginNativeEncoding];
        _owner = command;
        _device = command.device;
    }
    return self;
}
- (uint64_t)globalTraceObjectID { return _traceID; }
- (NSUInteger)getType { return 1; }
- (uint64_t)getDriverUniqueID { return _traceID; }
- (id<MTLCommandBuffer>)commandBuffer { return (id<MTLCommandBuffer>)_owner; }
- (MTLDispatchType)dispatchType { return MTLDispatchTypeSerial; }
#include "System/EncoderCommands.inc"
#include "xMetalComputeBindings.inc"
#define XMETAL_COMPUTE_TABLES
#include "System/TableBindings.inc"
#undef XMETAL_COMPUTE_TABLES
#include "System/IndirectCompute.inc"
- (void)setBufferOffset:(NSUInteger)offset atIndex:(NSUInteger)i
{
    [self checkActive];
    if (i < maxBufferSlots && offset < _buffers[i].length) _offsets[i] = offset;
    else [_owner recordWork:nil error:kIOReturnBadArgument];
}
- (void)setBuffers:(const id<MTLBuffer> __unsafe_unretained *)buffers
           offsets:(const NSUInteger *)offsets withRange:(NSRange)r
{
    if (![self validRange:r capacity:maxBufferSlots data:offsets ? buffers : nullptr]) return;
    for (NSUInteger i=0; i<r.length; ++i)
        [self setBuffer:(xMetalBuffer *)buffers[i] offset:offsets[i] atIndex:r.location+i];
}
- (void)setTextures:(const id<MTLTexture> __unsafe_unretained *)textures withRange:(NSRange)r
{
    if (![self validRange:r capacity:maxTextureSlots data:textures]) return;
    for (NSUInteger i=0; i<r.length; ++i)
        [self setTexture:(xMetalTexture *)textures[i] atIndex:r.location+i];
}
- (void)checkActive
{
    if (!_owner) [NSException raise:NSInternalInconsistencyException format:@"Compute encoder already ended"];
}
- (void)setComputePipelineState:(xMetalComputePipelineState *)state
{
    [self checkActive];
    if (![state isMemberOfClass:xMetalComputePipelineState.class] || state.device != _device) {
        [_owner recordWork:nil error:kIOReturnBadArgument];
        return;
    }
    _state = state;
}
- (void)setImageblockWidth:(NSUInteger)width height:(NSUInteger)height
{
    [self checkActive];
    // The encoder may receive the imageblock extent before the pipeline.
    // Each dispatch checks the selected pipeline's layout and local size.
    if (!width || !height || width > 256 || height > 256) {
        [_owner recordWork:nil error:kIOReturnUnsupported];
        return;
    }
    _imageblock = MTLSizeMake(width, height, 1);
}
- (void)setBuffer:(xMetalBuffer *)buffer offset:(NSUInteger)offset atIndex:(NSUInteger)index
{
    [self checkActive];
    if (index >= maxBufferSlots || (!buffer && offset) ||
        (buffer && (![buffer isMemberOfClass:xMetalBuffer.class] || buffer.device != _device || offset >= buffer.length))) {
        [_owner recordWork:nil error:kIOReturnBadArgument];
        return;
    }
    _buffers[index] = buffer;
    _tables[index] = nil;
    _offsets[index] = offset;
    _inline[index] = false;
}
- (void)setBytes:(const void *)bytes length:(NSUInteger)length atIndex:(NSUInteger)index
{
    [self checkActive];
    uint8_t snapshot[4096];
    if (index >= maxBufferSlots || !copyInlineBytes(*_device.session, snapshot, bytes, length)) {
        [_owner recordWork:nil error:kIOReturnBadArgument];
        return;
    }
    auto *buffer = [_device newBufferWithBytes:snapshot length:length options:MTLResourceStorageModeShared];
    if (!buffer) { [_owner recordWork:nil error:kIOReturnNoMemory]; return; }
    _buffers[index] = buffer;
    _tables[index] = nil;
    _offsets[index] = 0;
    _inline[index] = true;
}
- (void)setTexture:(xMetalTexture *)texture atIndex:(NSUInteger)index
{
    [self checkActive];
    if (index >= maxTextureSlots || (texture && (![texture isMemberOfClass:xMetalTexture.class] ||
        texture.device != _device || !shaderUsage(texture.usage)))) {
        [_owner recordWork:nil error:kIOReturnBadArgument];
        return;
    }
    _textures[index] = texture;
}
- (void)setSamplerState:(xMetalSamplerState *)sampler atIndex:(NSUInteger)index
{
    [self checkActive];
    if (index >= 16 || (sampler && (object_getClass(sampler) != objc_lookUpClass("xMetalSamplerState") ||
                                    sampler.device != _device))) {
        [_owner recordWork:nil error:kIOReturnBadArgument];
        return;
    }
    _samplers[index] = sampler;
}
- (void)setThreadgroupMemoryLength:(NSUInteger)length atIndex:(NSUInteger)index
{
    [self checkActive];
    if (index >= maxBufferSlots || length % 16 ||
        length > _device.maxThreadgroupMemoryLength - (_dynamicBytes - _threadgroupMemory[index])) {
        [_owner recordWork:nil error:kIOReturnBadArgument];
        return;
    }
    _dynamicBytes = _dynamicBytes - _threadgroupMemory[index] + length;
    _threadgroupMemory[index] = length;
}
- (BOOL)recordTextures:(MTLSize)groups threads:(MTLSize)threads
{
    const auto &layout = _state.program->textures();
    const auto side = layout.blockSide(), height = layout.blockHeight();
    if (!groups.width || groups.width > layout.maxDimension / side ||
        !groups.height || groups.height > layout.maxDimension / height ||
        groups.depth != 1 || threads.width != side || threads.height != height || threads.depth != 1) return NO;
    const bool filter = layout.imageblockFilter();
    const unsigned inputs = filter ? (layout.filterWeights ? 2 : 1) : 0;
    for (unsigned i = inputs; i < maxBufferSlots; ++i) if (_buffers[i]) return NO;
    if (!layout.acceptsImageblock(_imageblock.width, _imageblock.height)) return NO;
    auto *ordered = [NSMutableArray<xMetalTexture *> arrayWithCapacity:layout.readCount + 1];
    uint32_t x = uint32_t(groups.width * side), y = uint32_t(groups.height * height);
    bool boundTextures[maxTextureSlots]{};
    for (unsigned i = 0; i <= layout.readCount; ++i) {
        const auto index = i == layout.readCount ? layout.writeIndex : layout.readIndex[i];
        if (index >= maxTextureSlots || boundTextures[index]) return NO;
        boundTextures[index]=true;
        xMetalTexture *t = _textures[index];
        const uint32_t access = layout.requiredUsage(i);
        if (!t || t.textureType!=MTLTextureType2D ||
            (sampledSwizzle(t.swizzle) != xmetal::a8xx::identitySwizzle &&
             (i == layout.readCount || layout.readWriteImage || layout.implicitTile() || layout.mipFilter())) ||
            (t.buffer && (layout.implicitTile() || (!wholeBufferTexture(t) &&
                           (i == layout.readCount || filter || shaderUsage(t.usage) != 1)))) ||
            (layout.mipFilter() ? t.mipRoot!=t : t.mipRoot!=nil) ||
            (shaderUsage(t.usage) & access) != access || t.width > layout.maxDimension ||
            t.height > layout.maxDimension || (i && ordered.firstObject.pixelFormat != t.pixelFormat) ||
            (layout.mipFilter() ? (t.mipmapLevelCount<2 || t.mipmapLevelCount>15 || (i && t!=ordered.firstObject)) :
             (t.mipmapLevelCount!=1 || [ordered indexOfObjectIdenticalTo:t] != NSNotFound))) return NO;
        // Read slots precede the output in this dense binding order.
        layout.clipToSource(x, y, index, uint32_t(t.width), uint32_t(t.height));
        if (!layout.covers(i, x, y, uint32_t(t.width), uint32_t(t.height))) return NO;
        [ordered addObject:t];
    }
    for (unsigned i = 0; i < maxTextureSlots; ++i)
        if (_textures[i] && !boundTextures[i]) return NO;
    const auto firstFmt = storageFormat(ordered.firstObject.pixelFormat);
    const auto *program = [_state programForStorage:firstFmt];
    if (!program) {
        if (!filter && !layout.implicitTile() && !layout.imageblockSampleLength &&
            air::generalComputeStorageFormat(firstFmt) && [_state enableGeneralFallback]) {
            return [self recordGeneralCompute:groups threads:threads
                                     gridSize:MTLSizeMake(0, 0, 0) nonUniform:NO];
        }
        return NO;
    }
    const auto &used = program->textures();
    if (layout.readCount != used.readCount || layout.writeIndex != used.writeIndex ||
        layout.sourceBounds != used.sourceBounds || layout.halfTexel != used.halfTexel ||
        filter != used.imageblockFilter() || side != used.blockSide() || layout.readWriteImage != used.readWriteImage ||
        layout.filterWeights != used.filterWeights || layout.mipFilter()!=used.mipFilter() || height!=used.blockHeight() ||
        layout.imageblockSampleLength != used.imageblockSampleLength) return NO;
    for (uint32_t i = 0; i < layout.readCount; ++i)
        if (layout.readIndex[i] != used.readIndex[i] || layout.readShift[i][0] != used.readShift[i][0] ||
            layout.readShift[i][1] != used.readShift[i][1]) return NO;
    auto *work = [[xMetalTextureDispatch alloc] initWithState:_state groups:groups
                                                     textures:ordered imageblock:_imageblock];
    if (filter) {
        const auto &slots = program->interpolated().buffers;
        if (slots.size() != inputs || !work) return NO;
        for (unsigned i = 0; i < inputs; ++i) {
            const auto &slot = slots[i];
            const NSUInteger length = _buffers[i].length;
            if (slot.index != i || !slot.bytes || !slot.alignment || _offsets[i] % slot.alignment ||
                _offsets[i] > length || slot.bytes > length - _offsets[i]) return NO;
            [work bindUniform:_buffers[i] offset:_offsets[i] upload:_inline[i] atIndex:i];
        }
    }
    [_owner recordWork:work error:work ? kIOReturnSuccess : kIOReturnNoMemory];
    return YES;
}
- (BOOL)recordIndirectCompute:(MTLSize)groups threads:(MTLSize)threads
{
    const auto *tpl = _state.indirectTemplate;
    if (!tpl || _dynamicBytes ||
        std::any_of(std::begin(_samplers), std::end(_samplers), [](auto *s) { return s; }))
        return NO;
    if (tpl->imageblockSampleLength) {
        constexpr auto side = air::IndirectComputeLayout::tileSide;
        if (threads.width != side || threads.height != side || threads.depth != 1 || groups.depth != 1 ||
            _imageblock.width != side || _imageblock.height != side ||
            groups.width > UINT16_MAX / side || groups.height > UINT16_MAX / side) return NO;
    } else if (_imageblock.width || _imageblock.height) return NO;
    const auto limits = computeLimits(_device);
    const NSUInteger maxThreads = _state.maxTotalThreadsPerThreadgroup;
    if (!limits.total ||
        !groups.width || groups.width > UINT16_MAX ||
        !groups.height || groups.height > UINT16_MAX ||
        !groups.depth || groups.depth > UINT16_MAX ||
        !threads.width || threads.width > maxThreads ||
        !threads.height || threads.height > maxThreads ||
        !threads.depth || threads.depth > maxThreads)
        return NO;
    const uint64_t xy = uint64_t(threads.width) * threads.height;
    if (xy > maxThreads || xy * threads.depth > maxThreads ||
        uint64_t(groups.width) * threads.width > UINT32_MAX ||
        uint64_t(groups.height) * threads.height > UINT32_MAX ||
        uint64_t(groups.depth) * threads.depth > UINT32_MAX)
        return NO;
    const auto req = _state.requiredThreadsPerThreadgroup;
    if ((req.width || req.height || req.depth) &&
        (threads.width != req.width || threads.height != req.height || threads.depth != req.depth))
        return NO;

    auto *work = [[xMetalIndirectComputeDispatch alloc] initWithState:_state
                                                               groups:groups
                                                              threads:threads
                                                         readTextures:_readTextures
                                                        writeTextures:_writeTextures];
    if (!work) {
        [_owner recordWork:nil error:kIOReturnNoMemory];
        return YES;
    }
    for (const auto &slot : tpl->buffers) {
        if (slot.index >= maxBufferSlots || _tables[slot.index] || !_buffers[slot.index])
            return NO;
        xMetalBuffer *buf = _buffers[slot.index];
        const NSUInteger off = _offsets[slot.index];
        const uint64_t requiredBytes = (uint64_t(slot.minimumBytes) + 3u) & ~uint64_t(3);
        if ((off & 3) || (off % slot.alignment) || off > buf.length ||
            ((uint64_t(buf.length - off)) & ~uint64_t(3)) < requiredBytes)
            return NO;
        [work bindBuffer:buf offset:off index:slot.index upload:_inline[slot.index]];
    }
    [_owner recordWork:work error:kIOReturnSuccess];
    return YES;
}
- (BOOL)recordGeneralCompute:(MTLSize)groups threads:(MTLSize)threads
                    gridSize:(MTLSize)gridSize nonUniform:(BOOL)nonUniform
{
    const auto *tpl = _state.generalTemplate;
    if (!tpl || !tpl->enabled()) return NO;
    std::shared_ptr<air::GeneralComputeLayout> recordLayout;
    if (!tpl->recordTables.empty()) {
        try {
            auto records=tpl->recordTables;
            for (auto &r:records) {
                if (r.index>=maxBufferSlots || !r.stride || !_buffers[r.index]) return NO;
                const auto at=_offsets[r.index], bytes=_buffers[r.index].length;
                if (at>bytes || (at&7)) return NO;
                const uint64_t count=(bytes-at)/r.stride;
                if (!count || count>air::GeneralComputeLayout::maxSamples) return NO;
                r.count=uint32_t(count);
            }
            recordLayout=std::make_shared<air::GeneralComputeLayout>(*tpl);
            if (!recordLayout->expandRecords(records)) return NO;
            tpl=recordLayout.get();
        } catch (const std::bad_alloc &) { return NO; }
    }
    if (tpl->dualMip) {
        if (nonUniform || threads.width!=20 || threads.height!=20 || threads.depth!=1 ||
            _imageblock.width!=32 || _imageblock.height!=32 || groups.depth!=1) return NO;
    } else if (tpl->imageblockSampleLength) {
        const NSUInteger scale=tpl->subsampledImageblock ? 2 : 1;
        if (nonUniform || threads.depth != 1 || _imageblock.width != scale*threads.width ||
            _imageblock.height != scale*threads.height || (tpl->subsampledImageblock && groups.depth!=1)) return NO;
    } else if (_imageblock.width || _imageblock.height) return NO;
    const auto limits = computeLimits(_device);
    const NSUInteger maxThreads = _state.isGeneralCompute ? _state.maxTotalThreadsPerThreadgroup : limits.total;
    if (!limits.total ||
        !groups.width || groups.width > UINT16_MAX ||
        !groups.height || groups.height > UINT16_MAX ||
        !groups.depth || groups.depth > UINT16_MAX ||
        !threads.width || threads.width > maxThreads ||
        !threads.height || threads.height > maxThreads ||
        !threads.depth || threads.depth > maxThreads)
        return NO;
    const uint64_t xy = uint64_t(threads.width) * threads.height;
    if (xy > maxThreads || xy * threads.depth > maxThreads ||
        uint64_t(groups.width) * threads.width > UINT32_MAX ||
        uint64_t(groups.height) * threads.height > UINT32_MAX ||
        uint64_t(groups.depth) * threads.depth > UINT32_MAX)
        return NO;
    if (_state.isGeneralCompute) {
        const auto req = _state.requiredThreadsPerThreadgroup;
        if ((req.width || req.height || req.depth) &&
            (threads.width != req.width || threads.height != req.height || threads.depth != req.depth))
            return NO;
    }
    if (nonUniform) {
        if (!gridSize.width || !gridSize.height || !gridSize.depth ||
            gridSize.width > UINT32_MAX || gridSize.height > UINT32_MAX || gridSize.depth > UINT32_MAX ||
            (gridSize.width + threads.width - 1) / threads.width != groups.width ||
            (gridSize.height + threads.height - 1) / threads.height != groups.height ||
            (gridSize.depth + threads.depth - 1) / threads.depth != groups.depth)
            return NO;
    }

    std::array<uint32_t, 31> tgBytes{};
    uint64_t totalTgBytes = tpl->dualMip ? (32*32+20*20)*8 :
        xy * tpl->imageblockSampleLength * (tpl->subsampledImageblock ? 4 : 1);
    if (totalTgBytes > air::GeneralComputeLayout::maxSharedBytes) return NO;
    for (const auto &slot : tpl->threadgroupMemory) {
        if (slot.index >= maxBufferSlots) return NO;
        const NSUInteger len = _threadgroupMemory[slot.index];
        if (len < slot.bytes || (len % 16) || len > air::GeneralComputeLayout::maxSharedBytes ||
            len > air::GeneralComputeLayout::maxSharedBytes - totalTgBytes)
            return NO;
        tgBytes[slot.index] = uint32_t(len);
        totalTgBytes += len;
    }

    auto *work = [[xMetalGeneralComputeDispatch alloc] initWithState:_state
                                                              groups:groups
                                                             threads:threads
                                                            gridSize:gridSize
                                                          nonUniform:nonUniform
                                                    threadgroupBytes:tgBytes];
    if (!work) {
        [_owner recordWork:nil error:kIOReturnNoMemory];
        return YES;
    }

    [work setRecordLayout:recordLayout];
    const auto inTable=[](const auto &s) { return s.argumentBuffer!=UINT32_MAX; };
    const bool indirectStorage=std::any_of(tpl->storages.begin(),tpl->storages.end(),inTable);
    const bool indirectSample=tpl->sampleRange || std::any_of(tpl->samples.begin(),tpl->samples.end(),inTable);
    [work allowReads:_readBuffers writes:_writeBuffers
            textures:(indirectSample || indirectStorage) ? _readTextures : nil
             outputs:indirectStorage ? _writeTextures : nil];
    for (const auto &slot : tpl->buffers) {
        if (slot.argumentBuffer!=UINT32_MAX) {
            if (!tpl->validBufferSource(slot) || slot.write || slot.pointerCount) return NO;
            continue;
        }
        if (slot.index >= maxBufferSlots || (slot.write && _inline[slot.index])) return NO;
        const bool visible=[_state visibleTableAtIndex:slot.index];
        if (visible && (slot.write || _inline[slot.index] || _offsets[slot.index])) return NO;
        xMetalBuffer *buf = visible ?
            xMetalVisibleTableBuffer(_tables[slot.index],_state,MTLRenderStages(0)) : _buffers[slot.index];
        if (!buf || (!visible && _tables[slot.index])) return NO;
        NSUInteger off = _offsets[slot.index];
        uint64_t requiredBytes = (uint64_t(slot.minimumBytes) + 3u) & ~uint64_t(3);
        for (const auto &a : [_state generalStageInputs]) if (a.buffer==slot.index) {
            const uint64_t n=nonUniform ? gridSize.width : uint64_t(groups.width)*threads.width;
            if (_stageIndirect || (_stageRegion.size.width && _stageRegion.size.width<n) ||
                _stageRegion.origin.x>(NSUIntegerMax-off)/a.stride ||
                n-1>(UINT32_MAX-requiredBytes)/a.stride) return NO;
            off+=_stageRegion.origin.x*a.stride;
            requiredBytes+=(n-1)*a.stride;
            break;
        }
        if ((off & 3) || (off % slot.alignment) || off > buf.length ||
            ((uint64_t(buf.length - off)) & ~uint64_t(3)) < requiredBytes)
            return NO;
        [work bindBuffer:buf offset:off index:slot.index upload:_inline[slot.index]];
    }

    for (const auto &slot : tpl->samples) {
        if (slot.argumentBuffer!=UINT32_MAX) {
            if (!tpl->validSampleSource(slot)) return NO;
            [work bindSample:nil index:slot.index];
            continue;
        }
        if (slot.index >= maxTextureSlots || !_textures[slot.index]) return NO;
        xMetalTexture *tex = _textures[slot.index];
        if (!validGeneralSample(_device,tex,slot)) return NO;
        [work bindSample:tex index:slot.index];
    }

    for (const auto &slot : tpl->storages) {
        if (slot.argumentBuffer!=UINT32_MAX) {
            if (!tpl->validStorageSource(slot)) return NO;
            [work bindStorage:nil index:slot.index];
            continue;
        }
        if (slot.index >= maxTextureSlots || !_textures[slot.index]) return NO;
        xMetalTexture *tex = _textures[slot.index];
        if (!validGeneralStorage(_device,tex,*tpl,slot)) return NO;
        [work bindStorage:tex index:slot.index];
    }

    for (const auto &slot : tpl->samplers) {
        if (slot.inlineBound) continue;
        if (slot.argumentBuffer!=UINT32_MAX) {
            if (!tpl->validSamplerSource(slot)) return NO;
            [work bindSampler:nil index:slot.index];
            continue;
        }
        if (slot.index >= 16 || !_samplers[slot.index]) return NO;
        sm8850gpu::draw::FragmentSampler checkSampler{};
        if (!fragmentSampler(_device, _samplers[slot.index], slot.index, checkSampler)) return NO;
        [work bindSampler:_samplers[slot.index] index:slot.index];
    }

    [_owner recordWork:work error:kIOReturnSuccess];
    return YES;
}
- (BOOL)needsGeneralTextures
{
    if (!_state.program || _state.program->textures().format==air::TextureFormat::Invalid) return NO;
    const auto &layout=_state.program->textures();
    if (layout.imageblockFilter() || layout.implicitTile() || layout.imageblockSampleLength || layout.mipFilter()) return NO;
    for (unsigned i=0; i<=layout.readCount; ++i) {
        const auto slot=i==layout.readCount ? layout.writeIndex : layout.readIndex[i];
        if (slot>=maxTextureSlots) return NO;
        auto *t=_textures[slot];
        if (sharedSrgbTarget(t)) return [_state enableGeneralFallback];
        if (t.storageMode==MTLStorageModePrivate && (t.usage&MTLTextureUsageShaderWrite) &&
            (t.pixelFormat==MTLPixelFormatBGRA8Unorm_sRGB || t.pixelFormat==MTLPixelFormatR32Float ||
             t.pixelFormat==video420::combinedFormat)) return [_state enableGeneralFallback];
    }
    return NO;
}
- (void)dispatchThreads:(MTLSize)grid threadsPerThreadgroup:(MTLSize)threads
{
    [self checkActive];
    if (_state && (_state.isGeneralCompute || [self needsGeneralTextures])) {
        if (!threads.width || !threads.height || !threads.depth ||
            !grid.width || !grid.height || !grid.depth) {
            [_owner recordWork:nil error:kIOReturnBadArgument];
            return;
        }
        const bool nonUniform = (grid.width % threads.width) != 0 ||
                                (grid.height % threads.height) != 0 ||
                                (grid.depth % threads.depth) != 0;
        const MTLSize groups = MTLSizeMake((grid.width + threads.width - 1) / threads.width,
                                           (grid.height + threads.height - 1) / threads.height,
                                           (grid.depth + threads.depth - 1) / threads.depth);
        if (![self recordGeneralCompute:groups threads:threads gridSize:grid nonUniform:nonUniform]) {
            const auto *tpl = _state.generalTemplate;
            logGeneralFailure("encode-grid", kIOReturnBadArgument, threads,
                              tpl ? uint32_t(tpl->buffers.size()) : 0u,
                              tpl ? tpl->sampleCount() : 0u,
                              tpl ? uint32_t(tpl->storages.size()) : 0u,
                              tpl ? tpl->boundSamplerCount() : 0u, 0u, nonUniform);
            [_owner recordWork:nil error:kIOReturnBadArgument];
        }
        return;
    }
    if (_state && _state.isIndirectCompute) {
        if (!threads.width || !threads.height || !threads.depth ||
            !grid.width || !grid.height || !grid.depth ||
            grid.width % threads.width || grid.height % threads.height || grid.depth % threads.depth) {
            [_owner recordWork:nil error:kIOReturnUnsupported];
            return;
        }
        [self dispatchThreadgroups:MTLSizeMake(grid.width / threads.width,
                                               grid.height / threads.height,
                                               grid.depth / threads.depth)
             threadsPerThreadgroup:threads];
        return;
    }
    if (!threads.width || !threads.height || threads.depth != 1 || grid.depth != 1) {
        [_owner recordWork:nil error:kIOReturnUnsupported];
        return;
    }
    if (grid.width % threads.width || grid.height % threads.height) {
        // A partial group is safe only if each extra lane is proven to
        // exit at the source-size test, before either memory access.
        const auto *layout = _state ? &_state.program->textures() : nullptr;
        xMetalTexture *input = layout && layout->sourceBounds && layout->readCount == 1 &&
            layout->readIndex[0] < maxTextureSlots ? _textures[layout->readIndex[0]] : nil;
        if (!input || threads.width != 8 || threads.height != 8 || !grid.width || !grid.height ||
            grid.width > layout->maxDimension || grid.height > layout->maxDimension ||
            (grid.width % 8 && input.width > grid.width) || (grid.height % 8 && input.height > grid.height)) {
            [_owner recordWork:nil error:kIOReturnUnsupported];
            return;
        }
        grid.width = (grid.width + 7) & ~NSUInteger(7);
        grid.height = (grid.height + 7) & ~NSUInteger(7);
    }
    [self dispatchThreadgroups:MTLSizeMake(grid.width / threads.width, grid.height / threads.height, grid.depth)
        threadsPerThreadgroup:threads];
}
- (void)dispatchThreadgroups:(MTLSize)groups threadsPerThreadgroup:(MTLSize)threads
{
    [self checkActive];
    if (_state && (_state.isGeneralCompute || [self needsGeneralTextures])) {
        if (![self recordGeneralCompute:groups threads:threads gridSize:MTLSizeMake(0, 0, 0) nonUniform:NO]) {
            const auto *tpl = _state.generalTemplate;
            logGeneralFailure("encode", kIOReturnBadArgument, threads,
                              tpl ? uint32_t(tpl->buffers.size()) : 0u,
                              tpl ? tpl->sampleCount() : 0u,
                              tpl ? uint32_t(tpl->storages.size()) : 0u,
                              tpl ? tpl->boundSamplerCount() : 0u);
            [_owner recordWork:nil error:kIOReturnBadArgument];
        }
        return;
    }
    if (_state && _state.isIndirectCompute) {
        if (![self recordIndirectCompute:groups threads:threads]) {
            const auto *tpl = _state.indirectTemplate;
            logIndirectFailure("encode", kIOReturnBadArgument, threads,
                               tpl ? uint32_t(tpl->buffers.size()) : 0u,
                               tpl ? uint32_t(tpl->samples.size()) : 0u,
                               tpl ? uint32_t(tpl->storages.size()) : 0u);
            [_owner recordWork:nil error:kIOReturnBadArgument];
        }
        return;
    }
    if (_state && _state.program->vectorReduction()!=air::VectorReduction::None) {
        const auto *program=[_state programForThreads:threads];
        const bool image=_state.program->vectorReduction()==air::VectorReduction::Texture2D;
        if (!program || !groups.width || !groups.height || groups.width>UINT16_MAX || groups.height>UINT16_MAX ||
            groups.depth!=1 || (!image && (groups.width!=1 || groups.height!=1)) || _imageblock.width ||
            _imageblock.height || _threadgroupMemory[0]!=program->binary().shared_bytes ||
            _dynamicBytes!=_threadgroupMemory[0] || !_buffers[0] || !_buffers[2] || _inline[2] ||
            (image ? !_textures[0] : !_buffers[1])) {
            [_owner recordWork:nil error:kIOReturnBadArgument];
            return;
        }
        VectorGrid grid{groups,threads,_offsets[0],image?0:_offsets[1],_offsets[2],_threadgroupMemory[0]};
        auto *work=[[xMetalVectorDispatch alloc] initWithState:_state grid:grid constants:_buffers[0]
                                                       texture:image?_textures[0]:nil source:image?nil:_buffers[1]
                                                   destination:_buffers[2]];
        work.inlineConstants=_inline[0];
        work.inlineSource=!image && _inline[1];
        [_owner recordWork:work error:work?kIOReturnSuccess:kIOReturnNoMemory];
        return;
    }
    // Only shader-defined inline samplers and statically sized shared memory are executable.
    if (_dynamicBytes || std::any_of(std::begin(_samplers), std::end(_samplers), [](auto *s) { return s; })) {
        [_owner recordWork:nil error:kIOReturnUnsupported];
        return;
    }
    if (_state && _state.program->textureBufferFormat()!=air::TextureFormat::Invalid) {
        auto *a=_textures[0], *b=_textures[1];
        bool valid=a && b && a.textureType==MTLTextureTypeTextureBuffer &&
            b.textureType==MTLTextureTypeTextureBuffer && a.buffer && b.buffer && a.backing!=b.backing &&
            a.usage==MTLTextureUsageShaderRead && b.usage==MTLTextureUsageShaderWrite &&
            storageFormat(a.pixelFormat)!=air::TextureFormat::Invalid &&
            storageFormat(b.pixelFormat)==air::textureBufferOutput(storageFormat(a.pixelFormat)) &&
            !_imageblock.width && !_imageblock.height && groups.width && groups.width<=UINT32_MAX &&
            groups.height==1 && groups.depth==1 && threads.width==64 && threads.height==1 &&
            threads.depth==1 && groups.width<=std::min(a.width,b.width)/64;
        for (auto *buf:_buffers) if (buf) valid=false;
        for (unsigned i=2;i<maxTextureSlots;++i) if (_textures[i]) valid=false;
        if (!valid) { [_owner recordWork:nil error:kIOReturnBadArgument]; return; }
        auto *work=[[xMetalTextureDispatch alloc] initWithState:_state groups:groups
                                                      textures:@[a,b] imageblock:_imageblock];
        [_owner recordWork:work error:work ? kIOReturnSuccess : kIOReturnNoMemory];
        return;
    }
    if (_state && _state.program->textures().format != air::TextureFormat::Invalid) {
        if (![self recordTextures:groups threads:threads]) [_owner recordWork:nil error:kIOReturnBadArgument];
        return;
    }
    for (auto *t : _textures) if (t) {
        [_owner recordWork:nil error:kIOReturnBadArgument];
        return;
    }
    if (!_state || _imageblock.width || _imageblock.height || !groups.width || groups.width > UINT32_MAX ||
        groups.height != 1 || groups.depth != 1 ||
        threads.width != _state.maxTotalThreadsPerThreadgroup || threads.height != 1 || threads.depth != 1) {
        [_owner recordWork:nil error:kIOReturnBadArgument];
        return;
    }
    const auto &program = *_state.program;
    const auto &tree = program.reduction();
    const auto *ray=program.rayQuery();
    const NSUInteger src = ray ? ray->source : tree.threads ? tree.sourceIndex : 0;
    const NSUInteger dst = ray ? ray->destination : tree.threads ? tree.destinationIndex : 1;
    sm8850gpu::compute::BufferExtents extent{};
    const auto width = sm8850gpu::compute::elementWidth(program);
    if (!width || !sm8850gpu::compute::extents(program, uint32_t(groups.width), extent)) {
        [_owner recordWork:nil error:kIOReturnUnsupported];
        return;
    }
    if ((ray && (!_owner.retainedReferences || ray->scene>=maxBufferSlots || !_tables[ray->scene])) ||
        src >= maxBufferSlots || dst >= maxBufferSlots || !_buffers[src] || !_buffers[dst] ||
        _buffers[src] == _buffers[dst] || _inline[dst]) {
        [_owner recordWork:nil error:kIOReturnBadArgument];
        return;
    }
    const auto pointer=program.sourcePointerOffset();
    NSUInteger sourceOffset=_offsets[src];
    if (_state.usesStageInput) {
        auto start=_stageRegion.origin.x;
        if (_stageIndirect || (_stageRegion.size.width && _stageRegion.size.width<extent.invocations) ||
            start>(NSUIntegerMax-sourceOffset)/width) {
            [_owner recordWork:nil error:kIOReturnBadArgument];
            return;
        }
        sourceOffset+=start*width;
    }
    for (NSUInteger i = 0; i < maxBufferSlots; ++i) {
        if (!_buffers[i]) continue;
        if (i==src && pointer!=UINT32_MAX) continue;
        const uint64_t bytes = uint64_t(i == src ? extent.sourceWords : extent.destinationWords) * 4;
        const auto align=i==src ? std::min(16u,width) : sm8850gpu::compute::outputWidth(program,width);
        const auto offset=i==src?sourceOffset:_offsets[i];
        if ((i != src && i != dst) || offset % align || offset > _buffers[i].length ||
            bytes > _buffers[i].length - offset) {
            [_owner recordWork:nil error:kIOReturnBadArgument];
            return;
        }
    }
    if (pointer!=UINT32_MAX) {
        auto table=_buffers[src], output=_buffers[dst];
        const auto start=_offsets[src], to=_offsets[dst];
        if (start%8 || start>table.length || pointer>table.length-start ||
            !indirectArguments(_device,table,start+pointer,sizeof(MTLGPUAddress))) {
            [_owner recordWork:nil error:kIOReturnBadArgument];
            return;
        }
        NSSet<xMetalBuffer *> *buffers=[_readBuffers copy];
        auto state=_state;
        [_owner recordWork:[xMetalIndirectWork replay:^IOReturn(xMetalIndirectWork *sink,Session::Batch &batch) {
            MTLGPUAddress address=0;
            if (batch.hasPendingWrite(table.backing,start+pointer,sizeof(address))) return kXMetalBatchSplitRequired;
            if (!batch.readBuildInput(table.backing,start+pointer,&address,sizeof(address)))
                return kIOReturnBadArgument;
            const uint64_t size=uint64_t(extent.sourceWords)*4;
            NSUInteger offset=0;
            auto input=xMetalResolveArgumentAddress(state.device,address,size,width,buffers,nil,true,false,&offset);
            if (!input || input.backing==output.backing || input.backing==table.backing) return kIOReturnBadArgument;
            auto work=[[xMetalDispatch alloc] initWithState:state groups:uint32_t(groups.width)
                                                   source:input offset:offset destination:output offset:to];
            [sink recordWork:work error:work ? kIOReturnSuccess : kIOReturnNoMemory];
            return kIOReturnSuccess;
        } maySplit:YES] error:kIOReturnSuccess];
        return;
    }
    // Snapshot current bindings. Later encoder mutations cannot change this dispatch.
    xMetalDispatch *work = [[xMetalDispatch alloc] initWithState:_state groups:uint32_t(groups.width)
                                                   source:_buffers[src] offset:sourceOffset
                                              destination:_buffers[dst] offset:_offsets[dst]];
    work.inlineSource = _inline[src];
    if (ray) work.scene=_tables[ray->scene];
    [_owner recordWork:work error:work ? kIOReturnSuccess : kIOReturnNoMemory];
}
- (void)updateFence:(xMetalFence *)fence
{
    [self checkActive];
    [_owner recordFence:fence update:YES];
}
- (void)waitForFence:(xMetalFence *)fence
{
    [self checkActive];
    [_owner recordFence:fence update:NO];
}
- (void)endEncoding
{
    [self checkActive];
    [_owner recordEncoderLabel:self.label];
    [_owner endNativeEncoding];
    _owner = nil;
    _state = nil;
    _readBuffers = nil;
    _writeBuffers = nil;
    _readTextures = nil;
    _writeTextures = nil;
    for (auto &buffer : _buffers) buffer = nil;
    for (auto &table : _tables) table = nil;
    for (auto &texture : _textures) texture = nil;
    for (auto &sampler : _samplers) sampler = nil;
#if defined(XMETAL_DRIVER_BUNDLE)
    [super endEncoding];
#endif
}
@end

#include "xMetalComputeFactories.inc"
#include "xMetalFunctionFactories.inc"
