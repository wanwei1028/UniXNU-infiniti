// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "StageProfiles.hpp"
#include <atomic>
#include <mutex>
#if defined(XMETAL_DRIVER_BUNDLE)
#include <os/log.h>
#endif
#if defined(XMETAL_CAPTURE_FUNCTION_CONSTANTS) + defined(XMETAL_CAPTURE_QUARTZCORE_FRAGMENTS) + \
    defined(XMETAL_TRACE_QUARTZCORE_PRESETS) > 1
#error "Select a single xMetal capture mode"
#endif
#if defined(XMETAL_CAPTURE_QUARTZCORE_FRAGMENTS) || defined(XMETAL_TRACE_QUARTZCORE_PRESETS)
#include <mach-o/dyld.h>
#include <set>
#endif
#if defined(XMETAL_CAPTURE_FUNCTION_CONSTANTS) || defined(XMETAL_CAPTURE_QUARTZCORE_FRAGMENTS)
#include <cerrno>
#include <cstdio>
#include <fcntl.h>
#include <set>
#include <sys/stat.h>
#include <unistd.h>
#endif

namespace xmetal::profiles {
enum class Group { Function, Vertex, Fragment, Compute, General, Indirect };
struct Totals {
    uint64_t requests=0, memory=0, failed=0;
    air::Library::CacheStats disk{};
    void add(bool ran,bool ok,const air::Library::CacheStats &delta)
    {
        ++requests;
        failed+=!ok;
        memory+=ok && !ran;
        disk.probes+=delta.probes;
        disk.primaryHits+=delta.primaryHits;
        disk.fallbackHits+=delta.fallbackHits;
        disk.stores+=delta.stores;
        disk.published+=delta.published;
        disk.readOnly+=delta.readOnly;
        disk.busy+=delta.busy;
    }
};

// One request can try several compiler profiles. Count the in-memory lookup
// once and report every actual disk probe separately, including failed paths.
class Request {
    air::Library::CacheStats before_=air::Library::threadCacheStats();
public:
    bool ran=false;
    air::Library::CacheStats finish(Group group,bool specialized,bool ok) const
    {
        const auto delta=air::Library::threadCacheStats()-before_;
#if defined(XMETAL_DRIVER_BUNDLE)
        struct Bucket { std::mutex lock; Totals totals; };
        static Bucket buckets[6][2];
        static constexpr const char *groups[]{"function","vertex","fragment","compute","general","indirect"};
        auto &bucket=buckets[unsigned(group)][specialized];
        Totals t;
        {
            std::lock_guard<std::mutex> hold(bucket.lock);
            bucket.totals.add(ran,ok,delta);
            t=bucket.totals;
        }
        if (!(t.requests&(t.requests-1)) || !(t.requests%256))
            os_log(OS_LOG_DEFAULT,
                "xMetal cache group=%{public}s specialized=%{public}d requests=%{public}llu memory=%{public}llu "
                "failed=%{public}llu disk_probes=%{public}llu primary=%{public}llu fallback=%{public}llu misses=%{public}llu "
                "stores=%{public}llu published=%{public}llu read_only=%{public}llu busy=%{public}llu store_failures=%{public}llu",
                groups[unsigned(group)],int(specialized),t.requests,t.memory,t.failed,
                t.disk.probes,t.disk.primaryHits,t.disk.fallbackHits,t.disk.misses(),
                t.disk.stores,t.disk.published,t.disk.readOnly,t.disk.busy,t.disk.storeFailures());
#else
        (void)group; (void)specialized; (void)ok;
#endif
        return delta;
    }
};

#if defined(XMETAL_CAPTURE_QUARTZCORE_FRAGMENTS) || defined(XMETAL_TRACE_QUARTZCORE_PRESETS)
inline bool quartzProcess(const char *path) noexcept
{
    return path && !std::strcmp(path,"/usr/libexec/backboardd");
}
inline bool quartzProcess() noexcept
{
    static const bool match=[] {
        char executable[256]{};
        uint32_t size=sizeof(executable);
        return !_NSGetExecutablePath(executable,&size) && quartzProcess(executable);
    }();
    return match;
}

// Exact archiveDigest() of the 24A446 system QuartzCore.framework/default.metallib.
// A new system image must be qualified independently. No name-based fallback.
inline bool quartzRecord(const Words &w) noexcept
{
    static constexpr Digest archive{
        0xd9,0xae,0xe0,0xc5,0xbe,0xb3,0xf5,0x6f,
        0x49,0x33,0xde,0x96,0xdd,0x85,0x49,0xab,
        0xd3,0xbe,0xc1,0x3d,0x97,0xad,0x21,0xd6,
        0xcf,0xef,0x68,0xec,0xb4,0x7c,0x45,0xde
    };
    if (w.size()<header+trailer || w.size()>maxWords || w[0]!=magic || w[1]!=w.size() ||
        w[2]!=XMETAL_A840_CHIP_ID || w[4]!=uint32_t(air::Stage::Fragment) || w[5]!=uint32_t(Op::Graphics) ||
        !w[6] || w[6]>maxCount || w[7] || w.size()!=header+6*w[6]+trailer ||
        std::memcmp(w.data()+8,archive.data(),archive.size())) return false;
    auto digest=checksum(w);
    return !std::memcmp(w.data()+w.size()-trailer,digest.data(),digest.size());
}
#endif

#if defined(XMETAL_CAPTURE_QUARTZCORE_FRAGMENTS)
inline int openQuartzCapture(int base) noexcept
{
    struct stat st{};
    constexpr char leaf[]="org.unixnu.xmetal-qc-profiles";
    if (base<0 || fstat(base,&st) || !S_ISDIR(st.st_mode) || st.st_uid!=geteuid() || (st.st_mode&0022) ||
        (mkdirat(base,leaf,0700) && errno!=EEXIST)) return -1;
    const int dir=openat(base,leaf,O_DIRECTORY|O_RDONLY|O_NOFOLLOW|O_CLOEXEC);
    if (dir<0) return -1;
    int fd=-1;
    if (!fstat(dir,&st) && S_ISDIR(st.st_mode) && st.st_uid==geteuid() && !(st.st_mode&0077)) {
        char name[64];
        snprintf(name,sizeof(name),"quartz-%08x%08x.xfc",arc4random(),arc4random());
        fd=openat(dir,name,O_WRONLY|O_APPEND|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0600);
    }
    close(dir);
    return fd;
}
#endif

#if defined(XMETAL_CAPTURE_FUNCTION_CONSTANTS) || defined(XMETAL_CAPTURE_QUARTZCORE_FRAGMENTS)
// Keep raw XFC records private, even for backboardd.
class Writer {
    std::mutex lock_;
    std::set<Digest> seen_;
    int fd_=-1;
    size_t bytes_=0;
    int openCapture()
    {
#if defined(XMETAL_CAPTURE_QUARTZCORE_FRAGMENTS)
        if (!quartzProcess()) return -1;
        const int base=open("/private/var/mobile/Library/Caches/com.apple.backboardd",
                            O_DIRECTORY|O_RDONLY|O_NOFOLLOW|O_CLOEXEC);
        if (base<0) return -1;
        int fd=openQuartzCapture(base);
        close(base);
        return fd;
#else
        NSURL *cache=[NSFileManager.defaultManager URLsForDirectory:NSCachesDirectory
                                                          inDomains:NSUserDomainMask].firstObject;
        const char *root=cache.fileSystemRepresentation;
        if (!root || root[0]!='/') return -1;
        const int base=open(root,O_DIRECTORY|O_RDONLY|O_NOFOLLOW|O_CLOEXEC);
        if (base<0) return -1;
        constexpr char leaf[]="org.unixnu.xmetal-profiles";
        const bool exists=mkdirat(base,leaf,0700)==0 || errno==EEXIST;
        const int dir=exists ? openat(base,leaf,O_DIRECTORY|O_RDONLY|O_NOFOLLOW|O_CLOEXEC) : -1;
        close(base);
        if (dir<0) return -1;
        struct stat st{};
        int fd=-1;
        if (!fstat(dir,&st) && S_ISDIR(st.st_mode) && st.st_uid==geteuid() && !(st.st_mode&0077)) {
            char name[64];
            snprintf(name,sizeof(name),"capture-%d-%08x.xfc",getpid(),arc4random());
            fd=openat(dir,name,O_WRONLY|O_APPEND|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0600);
        }
        close(dir);
        return fd;
#endif
    }
public:
    ~Writer() { if (fd_>=0) close(fd_); }
    bool save(const Words &words)
    {
        std::lock_guard<std::mutex> hold(lock_);
        if (fd_==-2) throw std::runtime_error("xMetal capture stopped");
        Digest digest;
        std::memcpy(digest.data(),words.data()+words.size()-trailer,digest.size());
        if (seen_.count(digest)) return false;
        size_t remaining=words.size()*sizeof(uint32_t);
        if (remaining>maxFileBytes-bytes_)
            throw std::runtime_error("xMetal capture limit");
        if (fd_==-1) fd_=openCapture();
        if (fd_<0) throw std::runtime_error("Cannot open xMetal capture");
        auto p=reinterpret_cast<const uint8_t *>(words.data());
        while (remaining) {
            const auto n=write(fd_,p,remaining);
            if (n<0 && errno==EINTR) continue;
            if (n<=0) {
                close(fd_);
                fd_=-2;
                throw std::runtime_error("Cannot write xMetal capture");
            }
            remaining-=size_t(n);
            bytes_+=size_t(n);
            p+=n;
        }
        seen_.insert(digest);
        return true;
    }
};

inline Writer &writer() {static Writer instance; return instance;}
#endif

#if defined(XMETAL_TRACE_QUARTZCORE_PRESETS)
// Only these two fixed fragment templates in the qualified archive have
// function constants. Every selector below is a feature flag, enum, count or
// color operation opcode. Never log a caller's words, names, resources or data.
struct QuartzPreset {
    uint32_t entry=0;
    uint64_t present=0, flags=0, modes[3]{}, operations=0;
    uint32_t extensions=0;
    uint64_t tag=0;
};

inline bool quartzPreset(const Words &w, QuartzPreset &out) noexcept
{
    if (!quartzRecord(w) || (w[3]!=247 && w[3]!=248) || w[6]>60) return false;
    constexpr uint8_t flags[]{0,4,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25,26,27,
                              37,38,39,40,41,42,43,46,63,64};
    constexpr uint8_t modes[]{3,5,28,29,31,32,34,35,36,47,48,49,50,51,52,53,54,55,56,57,58,65,66};
    static_assert(std::size(flags)==33 && std::size(modes)==23);
    using Type=air::ConstantType;
    QuartzPreset p{};
    p.entry=w[3];
    unsigned required=0;
    // A separate bit for each optional binding distinguishes absence from zero.
    for (size_t i=header;i<w.size()-trailer;i+=6) {
        const uint32_t index=w[i], type=w[i+1], value=w[i+2];
        if ((i!=header && index<=w[i-6]) || w[i+3] || w[i+4] || w[i+5]) return false;
        auto flag=std::find(std::begin(flags),std::end(flags),index);
        auto mode=std::find(std::begin(modes),std::end(modes),index);
        if (flag!=std::end(flags)) {
            if (type!=uint32_t(Type::Bool) || value>1) return false;
            const unsigned bit=unsigned(flag-flags);
            p.present|=uint64_t(1)<<bit;
            p.flags|=uint64_t(value)<<bit;
            required+=index<=27 && index!=22;
        } else if (mode!=std::end(modes)) {
            if (type!=uint32_t(Type::UChar) || value>UINT8_MAX) return false;
            const unsigned slot=unsigned(mode-modes);
            p.present|=uint64_t(1)<<(33+slot);
            p.modes[slot/8]|=uint64_t(value)<<(8*(slot%8));
            required+=index==5;
        } else if (index==59 || index==60) {
            if (type!=uint32_t(Type::UChar4)) return false;
            p.present|=uint64_t(1)<<(56+index-59);
            p.operations|=uint64_t(value)<<(32*(index-59));
        } else if (index==61 || index==62) {
            if (type!=uint32_t(Type::UChar2) || value>UINT16_MAX) return false;
            p.present|=uint64_t(1)<<(58+index-61);
            p.extensions|=value<<(16*(index-61));
        } else return false;
    }
    if (required!=23) return false;
    std::memcpy(&p.tag,w.data()+w.size()-trailer,sizeof(p.tag));
    out=p;
    return true;
}

// One complete, independently verifiable event per distinct successful PSO.
// Sequence gaps remain visible if the system drops events. No filesystem I/O.
template<class Build> inline void captureQuartz(Build build) noexcept
{
    if (!quartzProcess()) return;
    try {
        const auto words=build();
        QuartzPreset p;
        if (!quartzPreset(words,p)) return;
#if defined(XMETAL_DRIVER_BUNDLE)
        static std::mutex lock;
        static std::set<Digest> seen;
        Digest digest;
        std::memcpy(digest.data(),words.data()+words.size()-trailer,digest.size());
        unsigned seq;
        {
            std::lock_guard<std::mutex> hold(lock);
            if (seen.size()>=2048 || !seen.insert(digest).second) return;
            seq=unsigned(seen.size());
        }
        os_log(OS_LOG_DEFAULT,
               "XMQCF1 seq=%{public}u entry=%{public}u present=%{public}llx flags=%{public}llx "
               "layout=%{public}llx image=%{public}llx filter=%{public}llx ops=%{public}llx "
               "ext=%{public}x tag=%{public}llx",
               seq,p.entry,p.present,p.flags,p.modes[0],p.modes[1],p.modes[2],p.operations,p.extensions,p.tag);
#endif
    } catch (const std::exception &) {
#if defined(XMETAL_DRIVER_BUNDLE)
        static std::atomic_flag reported=ATOMIC_FLAG_INIT;
        if (!reported.test_and_set()) os_log_error(OS_LOG_DEFAULT,"xMetal QuartzCore preset trace incomplete");
#endif
    }
}
#elif defined(XMETAL_CAPTURE_QUARTZCORE_FRAGMENTS)
// Called only after a successfully validated and uploaded direct PSO.
template<class Build> inline void captureQuartz(Build build) noexcept
{
    if (!quartzProcess()) return;
    bool match=false,saved=false,failed=false;
    try {
        const auto words=build();
        match=quartzRecord(words);
        if (match) saved=writer().save(words);
    } catch (const std::exception &) {
        failed=true;
    }
#if defined(XMETAL_DRIVER_BUNDLE)
    struct Stats { uint64_t requests=0,eligible=0,stored=0,errors=0; };
    static Stats counters;
    static std::mutex guard;
    Stats current;
    {
        std::lock_guard<std::mutex> hold(guard);
        ++counters.requests;
        counters.eligible+=match;
        counters.stored+=saved;
        counters.errors+=failed;
        current=counters;
    }
    if (!(current.requests&(current.requests-1)) || !(current.requests%32) ||
        (failed && current.errors==1) || (saved && current.stored==1))
        os_log(OS_LOG_DEFAULT,"XMQC1 requests=%{public}llu eligible=%{public}llu stored=%{public}llu errors=%{public}llu",
               current.requests,current.eligible,current.stored,current.errors);
#else
    (void)saved;
    (void)failed;
#endif
}
#endif

#if defined(XMETAL_CAPTURE_FUNCTION_CONSTANTS)
template<class Build> inline void capture(Build build) noexcept
{
    try {
        writer().save(build());
    } catch (const std::exception &) {
#if defined(XMETAL_DRIVER_BUNDLE)
        static std::atomic_flag reported=ATOMIC_FLAG_INIT;
        if (!reported.test_and_set()) os_log_error(OS_LOG_DEFAULT,"xMetal function capture incomplete");
#endif
    }
}
#else
template<class Build> inline void capture(Build) noexcept {}
#endif
}
