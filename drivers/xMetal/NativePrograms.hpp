// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "NativeAllocation.hpp"
#include "NativeCompositorTiming.hpp"
#include "xMetalAir.hpp"
#include <array>
#include <chrono>
#include <iterator>
#include <map>
#include <memory>
#include <mutex>
#include <tuple>
#include <utility>
#include <vector>

namespace xmetal::driver {

struct xMetalFunctionVariant;

struct ProgramSet {
    std::shared_ptr<const xMetalFunctionVariant> specialization;
    std::unique_ptr<air::Shader> primary, bgra, wide, fp16;
    // Smaller power-of-two workgroups use different machine code. Keep the
    // programs resident for as long as the PSO or a recorded command exists.
    std::vector<std::unique_ptr<air::Shader>> smallerGroups;
    const air::Shader *groupProgram(uint32_t x,uint32_t y) const {
        auto matches=[&](const auto &p) {
            return p && p->binary().local_size[0]==x && p->binary().local_size[1]==y;
        };
        if (matches(primary)) return primary.get();
        for (const auto &p:smallerGroups) if (matches(p)) return p.get();
        return nullptr;
    }
    std::vector<air::v2::ControlByte> controls;
    bool controlsAnalyzed = false; // A completed analysis may find no control bytes.
    // Encoder provenance for the qualified native graphics profile.
    bool directGraphics = false;
    bool directBuffers = false;
private:
    mutable std::mutex install_;
    mutable std::shared_ptr<Session> owner_;
    mutable std::atomic<uint64_t> resident_{0};
public:
    uint64_t allocatedSize() const { return resident_.load(std::memory_order_relaxed); }
    // Only after the pipeline and every specialization have been validated.
    // A failed upload rolls back this set and leaves the cache retryable.
    [[nodiscard]] IOReturn prepare(Session *s) const
    {
        if (!s || !primary) return kIOReturnBadArgument;
        std::lock_guard<std::mutex> once(install_);
        std::lock_guard<std::mutex> guard(s->lock_);
        if (s->failure_) return s->failure_;
        if (!s->client_.isOpen()) return kIOReturnNotOpen;
        if (owner_) return owner_.get() == s ? kIOReturnSuccess : kIOReturnNotPermitted;
        std::array<const air::Shader *,12> shaders{primary.get(),bgra.get(),wide.get(),fp16.get()};
        if (smallerGroups.size()>shaders.size()-4) return kIOReturnBadArgument;
        for (size_t i=0;i<smallerGroups.size();++i) shaders[i+4]=smallerGroups[i].get();
        uint64_t bytes = 0;
        for (size_t i = 0; i < std::size(shaders); ++i) {
            if (!shaders[i]) continue;
            const auto &b = shaders[i]->binary();
            const auto error = b.chip_id != s->device_.chip_id ? kIOReturnUnsupported :
                s->install(shaders[i], b.code, b.code_bytes);
            if (error) {
                while (i) {
                    --i;
                    if (shaders[i]) s->uninstall(shaders[i]);
                }
                return s->failure_ ? s->failure_ : error;
            }
            bytes += s->programs_.find(shaders[i])->second->mapping.bytes;
        }
        owner_ = s->shared_from_this();
        resident_.store(bytes,std::memory_order_relaxed);
        return kIOReturnSuccess;
    }
    ~ProgramSet()
    {
        if (!owner_) return;
        std::lock_guard<std::mutex> guard(owner_->lock_);
        for (const auto &p:smallerGroups) if (p) owner_->uninstall(p.get());
        for (auto *shader : {fp16.get(), wide.get(), bgra.get(), primary.get()})
            if (shader) owner_->uninstall(shader);
    }
};
using LiveProgram = std::shared_ptr<const ProgramSet>;

struct IndirectVariantKey {
    std::array<uint32_t, 3> localSize{};
    uint32_t simdWidth = 0;
    uint32_t compilerABI = 0;
    std::vector<air::TextureFormat> storageFormats;

    bool operator==(const IndirectVariantKey &other) const
    {
        return localSize == other.localSize && simdWidth == other.simdWidth &&
               compilerABI == other.compilerABI && storageFormats == other.storageFormats;
    }
};

inline constexpr uint32_t indirectComputeABI(uint32_t chip) noexcept
{
    return chip ^ (uint32_t(sizeof(xMetalBinary)) << 8) ^
           (uint32_t(sizeof(air::IndirectComputeLayout)) << 16) ^ UINT32_C(0x49433031);
}

// Thread-safe bounded variant cache for indirect multi-argument-buffer compute
// pipelines. Keeps ProgramSet's fixed 12-slot array untouched while uploading
// each concrete variant through LiveProgram::prepare(session).
class IndirectVariantCache final {
public:
    static constexpr size_t maxVariants = 32;
private:
    struct Entry {
        IndirectVariantKey key;
        LiveProgram program;
    };
    std::shared_ptr<const xMetalFunctionVariant> specialization_;
    mutable std::mutex compile_;
    mutable std::mutex lock_;
    std::vector<Entry> entries_;

    LiveProgram touchLocked(const IndirectVariantKey &key)
    {
        for (size_t i = 0; i < entries_.size(); ++i) {
            if (entries_[i].key == key) {
                auto found = entries_[i].program;
                if (i + 1 < entries_.size()) {
                    auto item = std::move(entries_[i]);
                    entries_.erase(entries_.begin() + ptrdiff_t(i));
                    entries_.push_back(std::move(item));
                }
                return found;
            }
        }
        return {};
    }
public:
    explicit IndirectVariantCache(std::shared_ptr<const xMetalFunctionVariant> spec = {})
        : specialization_(std::move(spec)) {}

    uint64_t allocatedSize() const
    {
        std::lock_guard<std::mutex> guard(lock_);
        uint64_t bytes = 0;
        for (const auto &entry : entries_)
            if (entry.program) bytes += entry.program->allocatedSize();
        return bytes;
    }

    void pinAll(std::vector<LiveProgram> &out) const
    {
        std::lock_guard<std::mutex> guard(lock_);
        for (const auto &entry : entries_)
            if (entry.program) out.push_back(entry.program);
    }

    size_t size() const
    {
        std::lock_guard<std::mutex> guard(lock_);
        return entries_.size();
    }

    template<class Compile>
    LiveProgram getOrCompile(const IndirectVariantKey &key, Session *session,
                             Compile compile, IOReturn *uploadError = nullptr)
    {
        if (uploadError) *uploadError = kIOReturnSuccess;
        if (!session) {
            if (uploadError) *uploadError = kIOReturnBadArgument;
            return {};
        }
        {
            std::lock_guard<std::mutex> guard(lock_);
            if (auto found = touchLocked(key)) return found;
        }
        // Destroy any evicted ProgramSet after both locks are released so
        // Session::uninstall never runs under compile_ or lock_.
        LiveProgram evicted;
        std::lock_guard<std::mutex> build(compile_);
        {
            std::lock_guard<std::mutex> guard(lock_);
            if (auto found = touchLocked(key)) return found;
        }
        auto shader = compile();
        if (!shader) return {};
        auto built = std::make_shared<ProgramSet>();
        built->specialization = specialization_;
        built->primary = std::move(shader);
        if (const auto status = built->prepare(session)) {
            if (uploadError) *uploadError = status;
            return {};
        }
        std::lock_guard<std::mutex> guard(lock_);
        if (auto found = touchLocked(key)) {
            evicted = std::move(built);
            return found;
        }
        if (entries_.size() >= maxVariants) {
            evicted = std::move(entries_.front().program);
            entries_.erase(entries_.begin());
        }
        entries_.push_back({key, built});
        return built;
    }
};

struct GeneralVariantKey {
    std::array<uint32_t, 3> localSize{};
    uint32_t simdWidth = 0;
    uint32_t compilerABI = 0;
    bool nonUniformGrid = false;
    std::vector<air::TextureFormat> storageFormats;
    std::vector<uint32_t> threadgroupBytes;
    air::ComputeRecordTables records{};

    bool operator==(const GeneralVariantKey &other) const
    {
        return localSize == other.localSize && simdWidth == other.simdWidth &&
               compilerABI == other.compilerABI && nonUniformGrid == other.nonUniformGrid &&
               storageFormats == other.storageFormats && threadgroupBytes == other.threadgroupBytes &&
               records == other.records;
    }
};

inline constexpr uint32_t generalComputeABI(uint32_t chip) noexcept
{
    return chip ^ (uint32_t(sizeof(xMetalBinary)) << 8) ^
           (uint32_t(sizeof(air::GeneralComputeLayout)) << 16) ^ UINT32_C(0x47433031);
}

class GeneralVariantCache final {
public:
    static constexpr size_t maxVariants = 32;
private:
    struct Entry {
        GeneralVariantKey key;
        LiveProgram program;
    };
    std::shared_ptr<const xMetalFunctionVariant> specialization_;
    mutable std::mutex compile_;
    mutable std::mutex lock_;
    std::vector<Entry> entries_;

    LiveProgram touchLocked(const GeneralVariantKey &key)
    {
        for (size_t i = 0; i < entries_.size(); ++i) {
            if (entries_[i].key == key) {
                auto found = entries_[i].program;
                if (i + 1 < entries_.size()) {
                    auto item = std::move(entries_[i]);
                    entries_.erase(entries_.begin() + ptrdiff_t(i));
                    entries_.push_back(std::move(item));
                }
                return found;
            }
        }
        return {};
    }
public:
    explicit GeneralVariantCache(std::shared_ptr<const xMetalFunctionVariant> spec = {})
        : specialization_(std::move(spec)) {}

    uint64_t allocatedSize() const
    {
        std::lock_guard<std::mutex> guard(lock_);
        uint64_t bytes = 0;
        for (const auto &entry : entries_)
            if (entry.program) bytes += entry.program->allocatedSize();
        return bytes;
    }

    void pinAll(std::vector<LiveProgram> &out) const
    {
        std::lock_guard<std::mutex> guard(lock_);
        for (const auto &entry : entries_)
            if (entry.program) out.push_back(entry.program);
    }

    size_t size() const
    {
        std::lock_guard<std::mutex> guard(lock_);
        return entries_.size();
    }

    template<class Compile>
    LiveProgram getOrCompile(const GeneralVariantKey &key, Session *session,
                             Compile compile, IOReturn *uploadError = nullptr)
    {
        if (uploadError) *uploadError = kIOReturnSuccess;
        if (!session) {
            if (uploadError) *uploadError = kIOReturnBadArgument;
            return {};
        }
        {
            std::lock_guard<std::mutex> guard(lock_);
            if (auto found = touchLocked(key)) return found;
        }
        LiveProgram evicted;
        std::lock_guard<std::mutex> build(compile_);
        {
            std::lock_guard<std::mutex> guard(lock_);
            if (auto found = touchLocked(key)) return found;
        }
        auto shader = compile();
        if (!shader) return {};
        auto built = std::make_shared<ProgramSet>();
        built->specialization = specialization_;
        built->primary = std::move(shader);
        if (const auto status = built->prepare(session)) {
            if (uploadError) *uploadError = status;
            return {};
        }
        std::lock_guard<std::mutex> guard(lock_);
        if (auto found = touchLocked(key)) {
            evicted = std::move(built);
            return found;
        }
        if (entries_.size() >= maxVariants) {
            evicted = std::move(entries_.front().program);
            entries_.erase(entries_.begin());
        }
        entries_.push_back({key, built});
        return built;
    }
};

struct NativeBuildTiming {
    using Clock = std::chrono::steady_clock;
    using Micros = std::chrono::microseconds;
    Micros wait{}, work{};
    bool ran = false;
    bool prefetchClaimed = false, prefetchReady = false;

    bool slow() const { return wait + work >= std::chrono::milliseconds(8); }

    static void acquire(std::unique_lock<std::mutex> &lock, NativeBuildTiming *timing)
    {
        if (!timing) return lock.lock();
        if (lock.try_lock()) return;
        const auto start = Clock::now();
        lock.lock();
        timing->wait = std::chrono::duration_cast<Micros>(Clock::now() - start);
    }

    template<class Build>
    static bool run(NativeBuildTiming *timing, Build build)
    {
        if (!timing) return build();
        const auto start = Clock::now();
        timing->ran = true;
        const bool ok = build();
        timing->work = std::chrono::duration_cast<Micros>(Clock::now() - start);
        return ok;
    }
};

class SlowCompileReports final {
    std::mutex lock_;
    ReportBudget budget_{};
public:
    bool take(ReportBudget *snapshot=nullptr)
    {
        std::lock_guard<std::mutex> hold(lock_);
        const auto now=std::chrono::duration_cast<std::chrono::nanoseconds>(
            NativeBuildTiming::Clock::now().time_since_epoch()).count();
        if (!budget_.allow(uint64_t(now),snapshot ? 256u : 16u)) return false;
        if (snapshot) *snapshot=budget_;
        return true;
    }
};

// A ticket is owned by a live function, never by the program it pins.
// The per-profile build mutex serializes the producer and first consumer.
class NativePrograms;
class FragmentPrefetch final {
    friend class NativePrograms;
    inline static std::atomic<unsigned> outstanding_{0};
    LiveProgram ready_;
    bool attempted_=false;
    bool reserved_=false;
    void release() {
        if (reserved_) {
            reserved_=false;
            outstanding_.fetch_sub(1, std::memory_order_relaxed);
        }
    }
public:
    static constexpr unsigned limit=32;
    ~FragmentPrefetch() { release(); }
    FragmentPrefetch()=default;
    FragmentPrefetch(const FragmentPrefetch &)=delete;
    FragmentPrefetch &operator=(const FragmentPrefetch &)=delete;
    static unsigned outstanding() { return outstanding_.load(std::memory_order_relaxed); }
};

class NativePrograms final {
    friend class FunctionVariants;
    std::weak_ptr<const xMetalFunctionVariant> specialization_;
    // The device, chip, catalog and canonical constant assignments are
    // fixed by this cache's owner. Each stage and archive symbol can have
    // separate compact, interpolated and point profiles. Planar export
    // precision also depends on the logical color slots.
    // Weak references release code as soon as states and commands do.
    struct Entry {
        std::mutex build;
        std::weak_ptr<const ProgramSet> live;
        std::weak_ptr<FragmentPrefetch> prefetch;
    };
    std::mutex table_;
    enum class Profile { Standard, DirectGraphics, PointGraphics, MultisampleFetch };
    std::map<std::tuple<air::Stage,std::string,Profile,uint16_t>, Entry> entries_;
    std::map<std::string, std::weak_ptr<IndirectVariantCache>> indirect_;
    std::map<std::string, std::weak_ptr<GeneralVariantCache>> general_;
    template<class Compiler>
    LiveProgram find(air::Stage stage, const std::string &name, Profile profile, Compiler compile,
                     NativeBuildTiming *timing, FragmentPrefetch *producer=nullptr, uint16_t planarMask=0)
    {
        if (timing) *timing = {};
        Entry *slot;
        {
            std::lock_guard<std::mutex> guard(table_);
            slot = &entries_[{stage,name,profile,planarMask}];
        }
        // Distinct functions may compile concurrently. Never invoke user
        // callbacks under either lock. A failed compilation is not cached.
        std::unique_lock<std::mutex> guard(slot->build, std::defer_lock);
        // A late speculative job must not occupy its serial lane waiting
        // for a foreground build that already owns this key. Contention
        // with a duplicate reservation can also skip a speculative build.
        // Foreground callers still serialize with the first producer.
        if (producer) {
            if (!guard.try_lock()) return {};
        } else {
            NativeBuildTiming::acquire(guard, timing);
        }
        auto pending=slot->prefetch.lock();
        if (producer) {
            // Foreground compilation may already have claimed this ticket.
            if (pending.get()!=producer || producer->attempted_) return {};
            producer->attempted_=true;
        } else if (pending) {
            if (timing) {
                timing->prefetchClaimed=true;
                timing->prefetchReady=bool(pending->ready_);
            }
            slot->prefetch.reset();
            pending->release();
            if (pending->ready_) return std::move(pending->ready_);
        }
        if (auto found = slot->live.lock()) return found;
        auto created = std::make_shared<ProgramSet>();
        created->specialization = specialization_.lock();
        if (!NativeBuildTiming::run(timing, [&] { return compile(*created); }) || !created->primary) return {};
        created->directGraphics = profile != Profile::Standard;
        slot->live = created;
        if (producer) producer->ready_=created;
        return created;
    }
public:
    std::shared_ptr<FragmentPrefetch> scheduleFragment(const std::string &name, bool &enqueue)
    {
        enqueue=false;
        Entry *slot;
        {
            std::lock_guard<std::mutex> guard(table_);
            slot=&entries_[{air::Stage::Fragment,name,Profile::DirectGraphics,0}];
        }
        // Never wait for an existing compilation at function creation.
        std::unique_lock<std::mutex> guard(slot->build,std::try_to_lock);
        if (!guard) return {};
        if (auto old=slot->prefetch.lock()) return old;
        if (!slot->live.expired()) return {};
        auto ticket=std::make_shared<FragmentPrefetch>();
        ticket->reserved_=true;
        if (FragmentPrefetch::outstanding_.fetch_add(1,std::memory_order_relaxed)>=FragmentPrefetch::limit) return {};
        enqueue=true;
        slot->prefetch=ticket;
        return ticket;
    }
    template<class Compiler>
    LiveProgram prefetchFragment(const std::string &name, FragmentPrefetch &ticket, Compiler build)
    {
        return find(air::Stage::Fragment,name,Profile::DirectGraphics,std::move(build),nullptr,&ticket);
    }
    template<class Compiler>
    LiveProgram get(air::Stage stage, const std::string &name, Compiler compile, NativeBuildTiming *timing = nullptr)
    {
        return find(stage, name, Profile::Standard, std::move(compile), timing);
    }
    template<class Compiler>
    LiveProgram getDirectGraphics(air::Stage stage, const std::string &name, Compiler compile,
                                  bool points = false, NativeBuildTiming *timing = nullptr, uint16_t planarMask = 0)
    {
        if (stage != air::Stage::Vertex && stage != air::Stage::Fragment) return {};
        return find(stage, name, points ? Profile::PointGraphics : Profile::DirectGraphics,
                    std::move(compile), timing, nullptr, planarMask);
    }
    template<class Compiler>
    LiveProgram getMultisampleFetch(const std::string &name, Compiler compile)
    {
        return find(air::Stage::Fragment, name, Profile::MultisampleFetch, std::move(compile), nullptr);
    }
    std::shared_ptr<IndirectVariantCache> indirectCache(const std::string &name)
    {
        std::lock_guard<std::mutex> guard(table_);
        auto &weak = indirect_[name];
        if (auto found = weak.lock()) return found;
        auto created = std::make_shared<IndirectVariantCache>(specialization_.lock());
        weak = created;
        return created;
    }
    std::shared_ptr<GeneralVariantCache> generalCache(const std::string &name)
    {
        std::lock_guard<std::mutex> guard(table_);
        auto &weak = general_[name];
        if (auto found = weak.lock()) return found;
        auto created = std::make_shared<GeneralVariantCache>(specialization_.lock());
        weak = created;
        return created;
    }
};

// One cache per validated catalog. Raw requests must include names and types:
// this cache returns validated bindings and reflection, not just shader code.
class FunctionSpecializations final {
    struct Key {
        std::string symbol;
        std::vector<std::array<uint32_t, 6>> values;
        std::vector<std::string> names;
        bool operator<(const Key &other) const {
            return std::tie(symbol, values, names) < std::tie(other.symbol, other.values, other.names);
        }
    };
    using Result = std::shared_ptr<const air::SpecializedFunction>;
    struct Slot {
        std::mutex build;
        Result result;
    };
    struct Cached {
        Result result;
        uint64_t lru;
    };
    static constexpr size_t maxEntries_ = 256;
    std::mutex table_;
    std::map<Key, Cached> ready_;
    std::map<Key, std::weak_ptr<Slot>> pending_;
    uint64_t clock_ = 0;

public:
    template<class Build>
    bool get(const std::string &symbol, const air::ConstantAssignments &bindings,
             air::SpecializedFunction &out, std::string *error, Build build, NativeBuildTiming *timing = nullptr)
    {
        if (timing) *timing = {};
        Key key{symbol, {}, {}};
        key.values.reserve(bindings.size());
        key.names.reserve(bindings.size());
        for (const auto &c : bindings) {
            key.values.push_back({c.index, uint32_t(c.type), c.bits, c.extra[0], c.extra[1], c.extra[2]});
            key.names.push_back(c.name);
        }
        Result result;
        std::shared_ptr<Slot> slot;
        {
            std::lock_guard<std::mutex> guard(table_);
            if (auto hit = ready_.find(key); hit != ready_.end()) {
                hit->second.lru = ++clock_;
                result = hit->second.result;
            } else {
                if (pending_.size() >= maxEntries_) {
                    for (auto it = pending_.begin(); it != pending_.end();) {
                        if (it->second.expired()) it = pending_.erase(it);
                        else ++it;
                    }
                }
                auto &entry = pending_[key];
                slot = entry.lock();
                if (!slot) entry = slot = std::make_shared<Slot>();
            }
        }
        if (!result) {
            std::unique_lock<std::mutex> buildLock(slot->build, std::defer_lock);
            NativeBuildTiming::acquire(buildLock, timing);
            result = slot->result;
            if (!result) {
                auto value = std::make_shared<air::SpecializedFunction>();
                std::string reason;
                const bool ok = NativeBuildTiming::run(timing, [&] { return build(*value, reason); });
                std::lock_guard<std::mutex> guard(table_);
                if (!ok) {
                    if (slot.use_count() == 1) pending_.erase(key);
                    if (error) *error = std::move(reason);
                    return false;
                }
                if (ready_.size() >= maxEntries_) {
                    auto victim = ready_.begin();
                    for (auto it = std::next(victim); it != ready_.end(); ++it)
                        if (it->second.lru < victim->second.lru) victim = it;
                    ready_.erase(victim);
                }
                ready_.emplace(key, Cached{value, ++clock_});
                pending_.erase(key);
                result = slot->result = std::move(value);
            }
        }
        out = *result;
        return true;
    }
};

struct xMetalFunctionVariant {
    air::ConstantAssignments bindings;
    mutable NativePrograms programs;
};

class FunctionVariants final {
    using Key = std::pair<std::string,std::vector<std::array<uint32_t,6>>>;
    std::map<Key,std::weak_ptr<const xMetalFunctionVariant>> variants_;
    std::mutex lock_;
    size_t sweep_ = 1;
public:
    std::shared_ptr<const xMetalFunctionVariant> get(const std::string &name, air::SpecializedFunction &fn)
    {
        Key key{name,fn.bindingKey()};
        std::lock_guard<std::mutex> hold(lock_);
        if (auto it = variants_.find(key); it != variants_.end())
            if (auto existing = it->second.lock()) return existing;
        if (variants_.size() >= sweep_) {
            for (auto it = variants_.begin(); it != variants_.end();)
                if (it->second.expired()) it = variants_.erase(it);
                else ++it;
            sweep_ = 2*variants_.size()+1;
        }
        auto created = std::make_shared<xMetalFunctionVariant>();
        created->bindings = std::move(fn.bindings);
        created->programs.specialization_ = created;
        variants_[std::move(key)] = created;
        return created;
    }
};
} // namespace xmetal::driver

#ifdef __OBJC__
#import "xMetalLibrary.h"
@interface xMetalDevice (ProgramStorage)
- (xmetal::driver::Session *)session;
@end
@interface xMetalFunction (CompiledVariant)
- (const xmetal::driver::xMetalFunctionVariant *)variant;
@end
@interface xMetalLibrary (CompiledPrograms)
- (xmetal::driver::NativePrograms *)nativePrograms;
@end
#endif
