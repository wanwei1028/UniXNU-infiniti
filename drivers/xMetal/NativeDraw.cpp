// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "NativeDraw.hpp"
#include "NativeTransformed.hpp"
#include "NativeUpload.hpp"
#include "NativeRenderStream.hpp"
#include "NativeIB2Capacity.hpp"
#include "A840FragmentTexture.hpp"
#include "xMetalAir.hpp"
#include <algorithm>
#include <cstdlib>
#include <cstring>
#if defined(XMETAL_DRIVER_BUNDLE)
#include <atomic>
#include <os/log.h>
#endif

namespace xmetal::driver {
namespace draw = sm8850gpu::draw;

static uint32_t privateUniformExtraWords(const xMetalBinary &v, const xMetalBinary &f) noexcept
{
    uint32_t extra = 0;
    for (const auto *stage : {&v, &f}) {
        if (stage->uniform_range_count)
            extra += 2u + 8u * stage->uniform_range_count;
    }
    return extra;
}

IOReturn NativeDraw::group(Session::Staging &stage, const Session::Batch::Item *items, size_t count,
                           NativeAdrenoAbiSubmitBuffer &ib)
{
    if (!items || !count || count > maxCommandOperations || !items[0].scope)
        return kIOReturnBadArgument;
    const auto &scope = *items[0].scope;
    auto pass = scope.pass;
#if XMETAL_ESTIMATED_FRAGMENTS
    if (scope.autoCoverage &&
        (pass.mode == a8xx::RenderMode::Automatic || scope.sysmemEligibleClear) &&
        !pass.estimatedFragments) {
        const auto pixels = uint64_t(pass.size.width)*pass.size.height;
        for (size_t i=0; i<count; ++i) {
            const auto n = items[i].access.estimatedFragments;
            if (!n || n > pixels || n > (1ull<<40)-pass.estimatedFragments) {
                pass.estimatedFragments = 0;
                break;
            }
            pass.estimatedFragments += n;
        }
    }
#endif
    const auto &first = items[0].access;
    const auto colors = scope.colors.mask ? scope.colors
        : (pass.count && pass.attachments[0].image.usage == a8xx::Color
               ? a8xx::ColorSlots::first(first.secondary() ? 2 : 1)
               : a8xx::ColorSlots{});
    bool dynamicBlend = false;
    bool hasStorage = false;
    bool gpuUniforms = false;
    // A query must remain wholly inside this IB. Never publish a partial
    // count when preparation split the render encoder at a barrier.
    uint32_t queries = 0;
    const Buffer *results = nullptr;
    auto begins = [&](size_t i) {
        return items[i].access.query && (!i || items[i-1].access.query != items[i].access.query);
    };
    auto ends = [&](size_t i) {
        return items[i].access.query && (i+1 == count || items[i+1].access.query != items[i].access.query);
    };
    uint32_t fetchMask = 0;
    for (size_t i=0; i<count; ++i) {
        const auto &access=items[i].access;
        if (begins(i)) {
            const auto &q = *access.query;
            const auto *b = q.buffer;
            if (!b || (results && b != results) || b->owner_.get() != &stage.owner ||
                !b->storage_ || b->storage_->surface || b->storage_->privateImage ||
                b->length_ > b->storage_->mapping.bytes || (q.offset & 7) ||
                q.offset > b->length_ || b->length_ - q.offset < 8) return kIOReturnBadArgument;
            if (!q.draws || q.draws > count - i || !ends(i + q.draws - 1) ||
                items[i + q.draws - 1].access.query != access.query) return kIOReturnUnsupported;
            results = b;
            ++queries;
        }
        if (access.storage()) {
            if (pass.count!=1u+unsigned(access.packedStorage()!=nullptr) || pass.requiresTileMemory ||
                (pass.mode!=a8xx::RenderMode::Automatic && pass.mode!=a8xx::RenderMode::Sysmem))
                return kIOReturnUnsupported;
            pass.mode=a8xx::RenderMode::Sysmem;
            hasStorage = true;
        }
        dynamicBlend |= access.dynamicBlend;
        pass.destinationReadMask |= access.destinationReads;
        if (access.additional) {
            fetchMask |= access.additional->physicalFetchMask;
            gpuUniforms |= access.additional->gpuUniforms;
        }
    }
    if (results) {
        for (size_t i=0; i<count; ++i) {
            const auto &a = items[i].access;
            if (a.reads(results) || a.write == results || a.secondary() == results ||
                a.storage() == results || a.packedStorage() == results) return kIOReturnBadArgument;
        }
        for (auto *b : scope.attachments) if (b == results) return kIOReturnBadArgument;
    }
    pass.destinationReadMask |= fetchMask;
    a8xx::PassPlan plan{};
    if (!fetchMask && !pass.estimatedFragments &&
        pass.destinationReadMask == scope.pass.destinationReadMask &&
        scope.hasCachedPlan) {
        plan = scope.cachedPlan;
        if (plan.colors != colors.count() || (plan.colors>1)!=bool(first.secondary()))
            return kIOReturnUnsupported;
    } else if (!a8xx::planPass(pass, plan) || plan.colors != colors.count() ||
        (plan.colors>1)!=bool(first.secondary())) {
        return kIOReturnUnsupported;
    }
    // Prefer GMEM for automatic framebuffer-fetch passes whenever the target
    // satisfies A840 tile alignment; unaligned linear targets (e.g. 64x64)
    // keep PassPlanner's verified linear SYSMEM FBFetch fallback.
    if (fetchMask && !hasStorage && pass.mode == a8xx::RenderMode::Automatic &&
        plan.mode == a8xx::RenderMode::Sysmem) {
        auto gmemPass = pass;
        gmemPass.mode = a8xx::RenderMode::Gmem;
        a8xx::PassPlan gmemPlan{};
        if (a8xx::planPass(gmemPass, gmemPlan) && gmemPlan.colors == colors.count() &&
            a8xx::gmemCapacity(gmemPass, gmemPlan)) {
            pass = gmemPass;
            plan = gmemPlan;
        }
    }
    // 1x multi-tile linear UI composite fast path (SYSMEM + CCU): avoid replaying
    // all draws across multiple GMEM tiles when there is no depth/stencil, no MSAA,
    // no UBWC, no FBFetch, and overdraw stays within the SYSMEM budget.
    static const bool preferSysmem1x = [] {
        const char *e = std::getenv("XMETAL_PREFER_SYSMEM_1X");
        return !(e && e[0] == '0' && e[1] == '\0');
    }();
    if (preferSysmem1x && first.program && !fetchMask && !hasStorage &&
        plan.depthIndex == UINT32_MAX && plan.stencilIndex == UINT32_MAX &&
        plan.mode == a8xx::RenderMode::Gmem && scope.sysmemEligibleClear &&
        plan.tiles.grid.width * plan.tiles.grid.height > 1u) {
        const uint64_t pixels = uint64_t(pass.size.width) * pass.size.height;
        const uint64_t weighted = pass.estimatedFragments * (pass.destinationReadMask ? 2u : 1u);
        if (!pass.estimatedFragments || weighted <= 2u * pixels) {
            auto sysPass = pass;
            sysPass.mode = a8xx::RenderMode::Sysmem;
            a8xx::PassPlan sysPlan{};
            if (a8xx::planPass(sysPass, sysPlan) && sysPlan.colors == colors.count() &&
                (!sysPlan.clearMask || a8xx::sysmemClearCapacity(sysPass, sysPlan))) {
                pass = sysPass;
                plan = sysPlan;
            }
        }
    }
    NativePassTiming::Sample probe{};
    auto &timing = stage.timing;
    const auto &color = pass.attachments[0];
    using Gate=NativePassTiming::Gate;
    auto gate=[&] {
        if (!stage.owner.measurePasses_) return Gate::Disabled;
        if (stage.scanout) return Gate::Scanout;
        if (queries) return Gate::Query;
        if (!first.program || !first.fragment) return Gate::NoShader;
        if (hasStorage || fetchMask) return Gate::SideEffects;
        if (pass.requiresTileMemory) return Gate::TileOnly;
        if (pass.area.width) return Gate::Area;
        if (pass.count!=1 || plan.colors!=1) return Gate::Attachments;
        if (color.image.samples!=1) return Gate::Multisample;
        if (color.memoryless) return Gate::Memoryless;
        if (color.store!=a8xx::StoreOp::Store) return Gate::Store;
        if (color.image.placement!=a8xx::Placement::Linear) return Gate::Nonlinear;
        if (color.image.exactLinearHeight) return Gate::ExactHeight;
        if (scope.pass.mode!=a8xx::RenderMode::Automatic && !scope.sysmemEligibleClear) return Gate::Fixed;
        if (count<=1 && !plan.clearMask) return Gate::Single;
        if (timing.count>=32) return Gate::Budget;
        return Gate::Eligible;
    }();
    if (gate==Gate::Eligible) {
        // Establish legality and capacity in both modes before running a trial.
        auto other = pass;
        const bool gmem = plan.mode == a8xx::RenderMode::Gmem;
        other.mode = gmem ? a8xx::RenderMode::Sysmem : a8xx::RenderMode::Gmem;
        a8xx::PassPlan candidate{};
        const auto legal = [](const auto &p, const auto &layout) {
            return layout.mode == a8xx::RenderMode::Gmem ? bool(a8xx::gmemCapacity(p, layout)) :
                layout.mode == a8xx::RenderMode::Sysmem &&
                (!layout.clearMask || a8xx::sysmemClearCapacity(p, layout));
        };
        if (a8xx::planPass(other, candidate) && candidate.colors == 1 && candidate.mode == other.mode &&
            legal(pass, plan) && legal(other, candidate)) {
            uint64_t identity = 0;
            for (size_t i = 0; i < count; ++i) {
                const auto &a = items[i].access;
                if (!a.program || !a.fragment) return kIOReturnBadArgument;
                // Session-local program identity is only a cost hint.
                identity = (identity ^ uintptr_t(a.program)) * 1099511628211ULL;
                identity = (identity ^ uintptr_t(a.fragment)) * 1099511628211ULL;
            }
            const auto pixels = uint64_t(pass.size.width) * pass.size.height;
            const auto coverage=NativePassTiming::coverage(pass.estimatedFragments,pixels);
            const auto &tilePlan=gmem ? plan : candidate;
            const auto &grid=tilePlan.tiles.grid;
            auto &timings=stage.owner.passTiming_;
            probe = timings.choose({pass.size.width, pass.size.height,
                color.image.rowBytes, uint32_t(count), coverage, uint32_t(color.image.format),
                uint32_t(color.load), pass.destinationReadMask, identity,
                grid.width, grid.height, tilePlan.allocations.pixels, stage.owner.info().gmem_bytes}, gmem);
#if defined(XMETAL_DRIVER_BUNDLE)
            if (stage.owner.logTiles_ && NativePassTiming::logSample(timings.clock)) {
                const auto &d=timings.last;
                // Do not print the key: it includes process-local shader pointers.
                os_log(OS_LOG_DEFAULT,
                       "XMTILE1 size=%{public}ux%{public}u format=%{public}u draws=%{public}u reads=%{public}u load=%{public}u grid=%{public}ux%{public}u pixels=%{public}u gmemBytes=%{public}u q256=%{public}u low=%{public}u high=%{public}u cut=%{public}u sysTicks=%{public}llu gmemTicks=%{public}llu source=%{public}u gmem=%{public}u sample=%{public}u",
                       d.width,d.height,d.format,d.draws,d.reads,d.load,d.gridX,d.gridY,d.tilePixels,d.gmemBytes,
                       d.coverage,d.threshold.low,d.threshold.high,d.threshold.cutoff,
                       (unsigned long long)d.sysTicks,(unsigned long long)d.gmemTicks,
                       unsigned(d.source),unsigned(d.gmem),unsigned(d.measure));
            }
#endif
            if (probe.gmem != gmem) { pass = other; plan = candidate; }
            if (!coverage) gate=Gate::NoCoverage;
        } else gate=Gate::NoAlternative;
    }
#if defined(XMETAL_DRIVER_BUNDLE)
    if (stage.owner.logTiles_) {
        auto &g=stage.owner.passTiming_.gates;
        static_assert(unsigned(Gate::Count)==19);
        if (g.note(gate))
            os_log(OS_LOG_DEFAULT,"XMGATE1 groups=%{public}llu counts=%{public}llu/%{public}llu/%{public}llu/%{public}llu/%{public}llu/%{public}llu/%{public}llu/%{public}llu/%{public}llu/%{public}llu/%{public}llu/%{public}llu/%{public}llu/%{public}llu/%{public}llu/%{public}llu/%{public}llu/%{public}llu/%{public}llu",
                   g.total, g.counts[unsigned(Gate::Disabled)], g.counts[unsigned(Gate::Scanout)],
                   g.counts[unsigned(Gate::Query)], g.counts[unsigned(Gate::NoShader)],
                   g.counts[unsigned(Gate::SideEffects)], g.counts[unsigned(Gate::TileOnly)],
                   g.counts[unsigned(Gate::Area)], g.counts[unsigned(Gate::Attachments)],
                   g.counts[unsigned(Gate::Multisample)], g.counts[unsigned(Gate::Memoryless)],
                   g.counts[unsigned(Gate::Store)], g.counts[unsigned(Gate::Nonlinear)],
                   g.counts[unsigned(Gate::ExactHeight)], g.counts[unsigned(Gate::Fixed)],
                   g.counts[unsigned(Gate::Single)], g.counts[unsigned(Gate::Budget)],
                   g.counts[unsigned(Gate::NoAlternative)], g.counts[unsigned(Gate::NoCoverage)],
                   g.counts[unsigned(Gate::Eligible)]);
    }
#endif
    const bool tiled = plan.mode != a8xx::RenderMode::Sysmem;
    const bool clearOnly = !first.program;
    if (clearOnly) {
        const auto storedClear = plan.clearMask & (plan.storeMask | plan.resolveMask);
        const auto loadedResolve = plan.loadMask & plan.resolveMask;
        if (count != 1 || first.fragment || !(storedClear | loadedResolve)) return kIOReturnBadArgument;
    }
    const bool depth = plan.depthIndex != UINT32_MAX, stencil = plan.stencilIndex != UINT32_MAX;
    // Retain the selected plan, not the requested Automatic policy.
    auto &trace = stage.layout;
    trace.mode = uint8_t(plan.mode);
    trace.width = uint16_t(pass.size.width);
    trace.height = uint16_t(pass.size.height);
    trace.colors = uint8_t(plan.colors);
    trace.samples = uint8_t(pass.attachments[0].image.samples);
    trace.read = uint8_t(pass.destinationReadMask);
    trace.fetch = uint8_t(fetchMask);
    trace.flags = (depth ? NativeIBTrace::Depth : 0) | (stencil ? NativeIBTrace::Stencil : 0) |
                  (clearOnly ? NativeIBTrace::ClearOnly : 0);
    for (size_t i=0; i<count; ++i) {
        const auto &a = items[i].access;
        if (a.additional && a.additional->indexed) trace.flags |= NativeIBTrace::Indexed;
        if (a.storage()) trace.flags |= NativeIBTrace::Storage;
    }
#if XMETAL_VSC
    const size_t firstPage = stage.live.size();
#endif
    a8xx::RenderTargets targets{};
    if (!queries && depth && pass.attachments[plan.depthIndex].load == a8xx::LoadOp::Clear &&
        !pass.destinationReadMask && plan.area.width == pass.size.width && plan.area.height == pass.size.height) {
        const a8xx::DepthOrder lrzOrder = first.testOrder;
        bool compatible = lrzOrder != a8xx::DepthOrder::None;
        bool hasLrzWriter = false;
        for (size_t i=0; compatible && i<count; ++i) {
            const auto &a = items[i].access;
            if (a.depthBiasOrClamp || (stencil && a.writesStencil) || a.testOrder != lrzOrder) {
                compatible = false;
                break;
            }
            if (!a.dynamicBlend && a.order == lrzOrder) hasLrzWriter = true;
        }
        const auto bytes = (compatible && hasLrzWriter) ? a8xx::lrzBytes(pass.attachments[plan.depthIndex].image) : 0;
        if (bytes) {
            Allocation *lrz = nullptr;
            const auto lrzError = stage.allocate(bytes,lrz,false,Session::Placement::PrivateImage);
            if (!lrzError) {
                targets.lrz = {lrz->mapping.gpuAddr,lrz->mapping.bytes};
                pass.lrz = lrzOrder;
            } else {
                if (stage.owner.failure_) return stage.owner.failure_;
                if (!Session::resourcePressure(lrzError)) return lrzError;
            }
        }
    }
    const auto extra = tiled ? a8xx::gmemCapacity(pass,plan)
                             : (plan.clearMask ? a8xx::sysmemClearCapacity(pass,plan) : 0u);
    if ((tiled || plan.clearMask) && !extra) return kIOReturnUnsupported;
    const bool writesDepth = first.fragment && first.fragment->interpolated().writesDepth;
    if (!queries && !tiled && !clearOnly && !plan.clearMask && count == 1 && !depth && !stencil &&
        !writesDepth && !first.dynamicRaster && !dynamicBlend && !fetchMask) {
        const auto status = items[0].prepare(stage, ib, nullptr);
        if (!status) stage.rootSpace.orderedRender = !hasStorage && !gpuUniforms;
        return status;
    }
    Allocation *commands = nullptr;
    uint32_t root = sm8850gpu::blit::pageBytes / sizeof(uint32_t) + ((extra + 15) & ~15u);
    root += queries * a8xx::queryResolveWords;
    size_t body = queries * a8xx::queryPairWords;
    bool dynamicRaster = false;
    for (size_t i = 0; !clearOnly && i < count; ++i) {
        const auto &item = items[i];
        const auto &a = item.access;
        if (item.scope != items[0].scope || a.engine != Session::Batch::Engine::Draw ||
            a.write != first.write || a.secondary() != first.secondary() || !a.program || !a.fragment ||
            a.attachments != &scope.attachments)
            return kIOReturnBadArgument;
        for (auto t:scope.attachments) if (a.reads(t)) return kIOReturnBadArgument;
        // appendTransformed always captures DrawAccess, even with one RT.
        body += ib2Capacity(a.program->binary(), a.fragment->binary(), bool(a.additional));
        if (a.additional) body += privateUniformExtraWords(a.program->binary(), a.fragment->binary());
        if (a.additional && a.additional->indexed) body += 14;
        if (i > 0 && (a.inPassBarrier || (a.additional && a.additional->framebufferFetch)))
            body += sm8850gpu::context::framebufferFetchBarrierWords(tiled);
        dynamicRaster |= a.dynamicRaster;
        if (depth || stencil) body += a8xx::DepthCommands{}.data.size();
    }
    if (dynamicRaster) body += count * RasterWords{}.size();
    if (dynamicBlend) body += count * a8xx::BlendCommands{}.data.size();
    if (fetchMask) body += 2;
    if (root > sm8850gpu::blit::maxIBWords || body > sm8850gpu::blit::maxIBWords)
        return kIOReturnNoSpace;
#if XMETAL_VSC
    namespace v = a8xx::vsc;
    const auto sharedTable = stage.fragment;
    size_t sharedUsed = sharedTable.used;
    auto &owner = stage.owner;
    NativeBinning bins{};
    v::Plan visibility{};
    IOReturn binAllocation = kIOReturnSuccess;
    const auto qualify = [&] {
        // A SYSMEM/GMEM timing trial must not also change binning policy.
        if (queries || !tiled || clearOnly || fetchMask || hasStorage || probe.measure ||
            stage.policy != Session::Programs::Resident ||
            pass.count > 3 || plan.area.width != pass.size.width || plan.area.height != pass.size.height ||
            owner.visibilitySerial_ == UINT64_MAX) return false;
        for (size_t i=0; i<count; ++i) {
            if (!items[i].access.additional || !items[i].access.program) return false;
            auto it = owner.programs_.find(items[i].access.program);
            xMetalBinningView drawView{};
            if (it == owner.programs_.end() || !it->second->binningOffset ||
                !xmetal_binary_binning(&items[i].access.program->binary(),&drawView,nullptr,0)) return false;
            if (!i) {
                bins.vs = drawView;
                bins.code = it->second->mapping.gpuAddr + it->second->binningOffset;
            }
        }
        if (v::plan(pass,{uint32_t(count)},owner.pitch_,owner.maxBytes_,visibility) != v::Decision::SerialAudit)
            return false;
        const uint32_t supplement = (v::overhead(visibility)+15u)&~15u;
        const auto child = (body+15u)&~size_t(15);
        if (!supplement || uint64_t(root)+supplement+2*child > sm8850gpu::blit::maxIBWords ||
            !stage.visibility.available(visibility.memory.allocation)) return false;
        // The VSC hardware/geometry checks above are hard limits. For a
        // legal one-color pass, learn whether the extra bin pass pays off.
        // Never measure both decisions using the same pair of timestamps.
        if (owner.measurePasses_ && !stage.scanout && timing.count<32 &&
            pass.count==1 && !hasStorage && !color.memoryless && !plan.resolveMask &&
            !plan.compressedMask && !dynamicBlend && !dynamicRaster &&
            color.store==a8xx::StoreOp::Store && first.fragment && count<=NativePassTiming::maxCoverage) {
            bool uniform=true;
            for (size_t i=1;i<count;++i)
                uniform &= items[i].access.program==first.program &&
                    items[i].access.fragment==first.fragment &&
                    bool(items[i].access.additional->indexed)==bool(first.additional->indexed);
            if (uniform) {
                const auto pixels=uint64_t(pass.size.width)*pass.size.height;
                const auto coverage=NativePassTiming::coverage(pass.estimatedFragments,pixels);
                const uint64_t programs=(uintptr_t(first.program)*1099511628211ULL)^
                    uintptr_t(first.fragment)^uint64_t(bool(first.additional->indexed));
                auto &cost=owner.visibilityTiming_;
                probe=cost.choose({pass.size.width,pass.size.height,color.image.rowBytes,uint32_t(count),
                    coverage,uint32_t(color.image.format),uint32_t(color.load),pass.destinationReadMask,programs,
                    plan.tiles.grid.width,plan.tiles.grid.height,plan.allocations.pixels,owner.info().gmem_bytes},
                    owner.pitch_.draw,owner.pitch_.primitive);
                if (probe.visibility && !probe.gmem) return false;
            }
        }
        binAllocation = stage.allocate((uint64_t(root)+supplement+2*child)*4,commands);
        if (binAllocation) return false;
        root += supplement;
        bins.capacity = uint32_t(child);
        bins.serial.bins = {commands->mapping.gpuAddr,commands->mapping.bytes,root+bins.capacity,0};
        return true;
    };
    const bool qualified = qualify();
    if (owner.failure_) return owner.failure_;
    if (binAllocation && !Session::resourcePressure(binAllocation)) return binAllocation;
#endif
    if (!commands) {
        if (auto error = stage.allocate((uint64_t(root) + body) * 4, commands)) return error;
    }
    // A damaged rectangle may fit one tile even on a large framebuffer.
    // planPass has validated nonzero tile dimensions for tiled passes.
    const auto &area = plan.area;
    const auto &tile = plan.tiles.tile;
    const bool replay = tiled && (area.width > tile.width - area.x % tile.width ||
                                  area.height > tile.height - area.y % tile.height);
    uint64_t scratch = 0;
    if (queries) {
        Allocation *samples = nullptr;
        const uint32_t bytes = queries * a8xx::querySlotBytes;
        if (auto error = stage.allocate(bytes,samples,false,Session::Placement::Scratch)) return error;
        if (!samples->address || bytes > samples->mapping.bytes) return kIOReturnInternalError;
        std::memset(samples->address,0,bytes);
        scratch = samples->mapping.gpuAddr;
    }
    NativeRenderStream stream{*commands, root, replay};
    auto finishMeasured = [&](IOReturn status) -> IOReturn {
        if (!status) stage.rootSpace = {commands, uint64_t(root) * sizeof(uint32_t),
            !queries && !hasStorage && !gpuUniforms && !probe.measure && !(trace.flags & NativeIBTrace::Vsc)};
        if (!status && queries) {
            if (ib.iova != commands->mapping.gpuAddr || ib.handle != commands->mapping.handle ||
                (ib.bytes & 3) || ib.bytes > uint64_t(root) * 4) return kIOReturnInternalError;
            uint32_t used = uint32_t(ib.bytes / 4);
            uint64_t cursor = scratch;
            for (size_t i=0; i<count; ++i) if (ends(i)) {
                const auto &q = *items[i].access.query;
                if (!a8xx::emitVisibilityResult(cursor,results->storage_->mapping.gpuAddr + q.offset,
                      q.boolean,q.accumulate,stream.data(),root,used)) return kIOReturnUnsupported;
                cursor += a8xx::querySlotBytes;
            }
            ib.bytes = size_t(used)*4;
        }
        if (status || !probe.measure) return status;
        if (!timing.page) {
            const auto error = stage.allocate(16 * 32, timing.page, false, Session::Placement::Scratch);
            if (error) {
                timing.page = nullptr;
                if (stage.owner.failure_) return stage.owner.failure_;
                return Session::resourcePressure(error) ? kIOReturnSuccess : error;
            }
        }
        const auto offset = 16 * timing.count;
        if (!timing.page->address || offset + 16 > timing.page->mapping.bytes ||
            ib.iova != commands->mapping.gpuAddr || ib.handle != commands->mapping.handle)
            return kIOReturnInternalError;
        std::memset(static_cast<uint8_t *>(timing.page->address) + offset, 0, 16);
        if (NativePassTiming::wrap(stream.data(), root, ib.bytes, timing.page->mapping.gpuAddr + offset)) {
            ib.bytes += 8 * NativePassTiming::words;
            timing.probes[timing.count++] = probe;
        }
        return kIOReturnSuccess;
    };
    stream.tiled = tiled;
    stream.dynamicRaster = dynamicRaster;
    stream.blendColors = dynamicBlend ? plan.colors : 0;
    stream.depth = depth;
    stream.stencil = stencil;
    stream.lrz = pass.lrz;
#if XMETAL_VSC
    if (qualified) stream.binning = &bins;
#endif
    auto bind = [&](const Buffer *buffer, const a8xx::ImageSpec &s, bool transient, a8xx::Allocation &bo) {
        if (!buffer || buffer->owner_.get() != &stage.owner) return false;
        if (transient) return !buffer->storage_;
        if (!buffer->storage_) return false;
        const auto &m = buffer->storage_->mapping;
        const bool gpuOnly = s.placement != a8xx::Placement::Linear;
        if (gpuOnly != (buffer->storage_->privateImage || buffer->storage_->ubwcCompanion) ||
            uint64_t(s.rowBytes) * s.height > buffer->length_) return false;
        bo = {m.gpuAddr, m.bytes};
        return true;
    };
    targets.clearDepth = scope.clearDepth;
    targets.clearStencil = scope.clearStencil;
    for (uint32_t i = 0; i < pass.count; ++i) {
        const auto &a = pass.attachments[i];
        if (i < plan.colors) {
            const auto buffer=i<2 ? (i ? first.secondary() : first.write) :
                scope.attachments[PassAttachments::extraColor(i)];
            if (!bind(buffer,a.image,a.memoryless,targets.color[i]) ||
                ((plan.resolveMask & (1u<<i)) && !bind(scope.attachments[PassAttachments::resolve(i)],
                                                      a.resolve,false,targets.resolve[i])))
                return kIOReturnBadArgument;
            targets.clear[i] = scope.clear[i];
        } else if (i == plan.depthIndex) {
            const auto *buf = scope.attachments[PassAttachments::depth];
            if (!bind(buf,a.image,a.memoryless,targets.depth)) return kIOReturnBadArgument;
            if (!a.memoryless && a.image.format == a8xx::Format::Depth32Float) {
                a8xx::ImageLayout zLayout{};
                if (!a8xx::layoutImage(a.image, zLayout)) return kIOReturnBadArgument;
                if (buf == scope.attachments[PassAttachments::stencil] || buf->length_ > zLayout.bytes) {
                    if (zLayout.bytes > targets.depth.bytes) return kIOReturnBadArgument;
                    targets.depth.bytes = zLayout.bytes;
                }
            }
        } else {
            const auto *buf = scope.attachments[PassAttachments::stencil];
            if (!bind(buf,a.image,a.memoryless,targets.stencil)) return kIOReturnBadArgument;
            if (!a.memoryless && a.image.format == a8xx::Format::Stencil8) {
                a8xx::ImageLayout sLayout{};
                if (!a8xx::layoutImage(a.image, sLayout)) return kIOReturnBadArgument;
                if (buf->length_ > sLayout.bytes) {
                    const auto *zBuf = scope.attachments[PassAttachments::depth];
                    a8xx::Placement zPlacement = a8xx::Placement::Tiled;
                    if (zBuf && zBuf == buf && plan.depthIndex != UINT32_MAX) {
                        zPlacement = pass.attachments[plan.depthIndex].image.placement;
                    } else if (buf->storage_->privateImage) {
                        const a8xx::ImageSpec zComp{a8xx::Format::Depth32Float, a8xx::Placement::PreferCompressed,
                                                    a.image.width, a.image.height, a8xx::Depth, a.image.samples};
                        a8xx::ImageLayout zCompLayout{};
                        if (a8xx::layoutImage(zComp, zCompLayout)) {
                            const uint64_t align = std::max<uint64_t>(4096u, sLayout.alignment);
                            const uint64_t compOff = (zCompLayout.bytes + align - 1) & ~(align - 1);
                            if (buf->length_ == compOff + sLayout.bytes)
                                zPlacement = a8xx::Placement::PreferCompressed;
                        }
                    }
                    const a8xx::ImageSpec zSpec{a8xx::Format::Depth32Float, zPlacement,
                                                a.image.width, a.image.height, a8xx::Depth, a.image.samples};
                    a8xx::ImageLayout zLayout{};
                    if (!a8xx::layoutImage(zSpec, zLayout)) return kIOReturnBadArgument;
                    const uint64_t align = std::max<uint64_t>(4096u, sLayout.alignment);
                    const uint64_t sOff = (zLayout.bytes + align - 1) & ~(align - 1);
                    if (buf->length_ != sOff + sLayout.bytes || sOff + sLayout.bytes > targets.stencil.bytes)
                        return kIOReturnBadArgument;
                    targets.stencil = {targets.stencil.base + sOff, sLayout.bytes};
                }
            }
        }
    }
    if (fetchMask && !a8xx::framebufferInputs(pass,fetchMask,targets.color,stream.inputs))
        return kIOReturnUnsupported;
    // IB2 is replayed for every GMEM tile. The end event accumulates into
    // the same slot. Only the parent writes the caller's 8-byte result.
    uint64_t cursor = scratch;
    auto sample = [&](bool end) {
        return a8xx::emitVisibilitySample(cursor,end,stream.data()+root,uint32_t(body),stream.bodyWords);
    };
    for (size_t i = 0; !clearOnly && i < count; ++i) {
        const auto &item = items[i];
        NativeAdrenoAbiSubmitBuffer unused{};
        if (begins(i) && !sample(false)) return kIOReturnUnsupported;
        if (auto error = item.prepare(stage, unused, &stream)) return error;
#if XMETAL_VSC
        if (stage.fragment.slot == sharedTable.slot) sharedUsed = stage.fragment.used;
#endif
        if (ends(i)) {
            if (!sample(true)) return kIOReturnUnsupported;
            cursor += a8xx::querySlotBytes;
        }
        if (unused.bytes || stream.draws != i + 1 || stream.bodyWords > body) return kIOReturnInternalError;
    }
    if (stream.bodyWords) {
        trace.childOffset = stream.rootCapacity * 4;
        trace.childBytes = stream.bodyWords * 4;
    }
    if (!tiled) {
        if (!plan.clearMask) return finishMeasured(stream.finish(ib));
        const auto &m = commands->mapping;
        const auto &bp = sm8850gpu::context::blitPrefix;
        if (clearOnly) {
            if (!commands->address || bp.size() > stream.rootCapacity) return kIOReturnNoSpace;
            auto *out = stream.data();
            std::copy(bp.begin(), bp.end(), out);
            uint32_t used = uint32_t(bp.size());
            if (!a8xx::emitSysmemClear(pass, targets, out, stream.rootCapacity, used))
                return kIOReturnBadArgument;
            ib = {m.handle, m.gpuAddr, size_t(used) * 4};
            stage.rootSpace = {commands, uint64_t(root) * sizeof(uint32_t), true};
            return kIOReturnSuccess;
        }
        constexpr size_t prefixWords = sm8850gpu::context::prefixWords;
        a8xx::Indirect packet{};
        if (!stream.draws || !commands->address || stream.prefix < prefixWords ||
            !a8xx::indirect({m.gpuAddr, m.bytes, stream.rootCapacity, stream.bodyWords}, packet))
            return kIOReturnBadArgument;
        const size_t drawHeadWords = stream.prefix - prefixWords;
        std::array<uint32_t, 384> savedHead{};
        std::array<uint32_t, 16> savedTail{};
        if (drawHeadWords > savedHead.size() || stream.tail > savedTail.size())
            return kIOReturnNoSpace;
        std::copy_n(stream.data() + prefixWords, drawHeadWords, savedHead.begin());
        std::copy_n(stream.data() + stream.prefix + 4, stream.tail, savedTail.begin());
        if (bp.size() > stream.rootCapacity) return kIOReturnNoSpace;
        auto *out = stream.data();
        std::copy(bp.begin(), bp.end(), out);
        uint32_t used = uint32_t(bp.size());
        if (!a8xx::emitSysmemClear(pass, targets, out, stream.rootCapacity, used))
            return kIOReturnBadArgument;
        if (drawHeadWords + packet.size() + stream.tail > stream.rootCapacity - used)
            return kIOReturnNoSpace;
        std::copy_n(savedHead.begin(), drawHeadWords, out + used);
        used += uint32_t(drawHeadWords);
        std::copy(packet.begin(), packet.end(), out + used);
        used += uint32_t(packet.size());
        std::copy_n(savedTail.begin(), stream.tail, out + used);
        used += uint32_t(stream.tail);
        ib = {m.handle, m.gpuAddr, size_t(used) * 4};
        return finishMeasured(kIOReturnSuccess);
    }
    trace.tileWidth = uint16_t(tile.width);
    trace.tileHeight = uint16_t(tile.height);
    if (pass.lrz != a8xx::DepthOrder::None) trace.flags |= NativeIBTrace::Lrz;
#if XMETAL_VSC
    if (stream.binning) {
        Allocation *scratch = nullptr;
        const auto error = stage.allocate(visibility.memory.allocation,scratch,false,Session::Placement::Scratch);
        if (!error) {
            trace.flags |= NativeIBTrace::Vsc;
            auto &s = bins.serial;
            s.range = {owner.device_.va_start,owner.device_.va_size,owner.maxBytes_};
            s.scratch = {scratch->mapping.gpuAddr,scratch->mapping.bytes};
            s.pitch = owner.pitch_;
            auto &pending = stage.visibility;
            auto &entry = pending.passes[pending.prepared];
            entry.first = pending.first;
            entry.ticket.serial = ++owner.visibilitySerial_;
            if (entry.lease.prepare(visibility,s.range,{s.scratch,static_cast<uint32_t *>(scratch->address),
                    size_t(s.scratch.bytes)},entry.ticket.serial) != v::Result::Prepared) return kIOReturnInternalError;
            ++pending.prepared;
        } else {
            if (owner.failure_) return owner.failure_;
            if (!Session::resourcePressure(error)) return error;
            stream.binning = nullptr;
        }
    }
#endif
    // A failed scratch or IB allocation can fall back to direct replay.
    // Never attribute that GPU interval to a binned pass.
#if XMETAL_VSC
    if (probe.visibility) {
        const bool binned=stream.binning!=nullptr;
        auto &cost=owner.visibilityTiming_;
        auto &d=cost.last;
        if (probe.gmem!=binned) {
            probe.measure=false;
            d.source=NativePassTiming::Source::Planner;
        }
        d.binned=binned;
        d.measure=probe.measure;
#if defined(XMETAL_DRIVER_BUNDLE)
        if (owner.logTiles_ && NativePassTiming::logSample(cost.timings.clock))
            os_log(OS_LOG_DEFAULT,
                   "XMVSC1 grid=%{public}ux%{public}u draws=%{public}u low=%{public}u high=%{public}u cut=%{public}u directTicks=%{public}llu binnedTicks=%{public}llu source=%{public}u binned=%{public}u sample=%{public}u",
                   d.gridX,d.gridY,d.draws,d.threshold.low,d.threshold.high,d.threshold.cutoff,
                   (unsigned long long)d.directTicks,(unsigned long long)d.binnedTicks,
                   unsigned(d.source),unsigned(d.binned),unsigned(d.measure));
#endif
    }
#endif
#if XMETAL_VSC
    const auto previousSamples = timing.count;
#endif
    const auto tileStatus = finishMeasured(stream.finishTiles(pass,targets,ib));
#if XMETAL_VSC
    if (!tileStatus && stream.binning && stage.visibility.prepared) {
        auto &entry = stage.visibility.passes[stage.visibility.prepared - 1];
        entry.pass = pass;
        entry.targets = targets;
        entry.stream = {commands->mapping.gpuAddr, commands->mapping.bytes, root, stream.bodyWords, stream.inputs.mask};
        entry.rootBo = commands;
        using Kind = NativeFaultRanges::Kind;
        auto &ranges = entry.ranges;
        const auto base = commands->mapping.gpuAddr;
        auto record = [&](Kind kind, unsigned slot, size_t draw, const Allocation *bo, uint64_t logical) {
            if (bo) ranges.add(base,kind,slot,uint16_t(draw),bo->mapping.gpuAddr,bo->mapping.bytes,logical);
        };
        auto buffer = [&](Kind kind, unsigned slot, size_t draw, const Buffer *b) {
            if (b) record(kind,slot,draw,b->storage_,b->length_);
        };
        record(Kind::Commands,0,0,commands,ib.bytes);
        const auto &bin = bins.serial.bins;
        ranges.add(base,Kind::Binning,0,0,base + uint64_t(bin.rootCapacity)*4,
                   uint64_t(bin.bodyWords)*4,uint64_t(bin.bodyWords)*4);
        const auto vsc = entry.lease.allocation();
        ranges.add(base,Kind::Vsc,0,0,vsc.base,vsc.bytes,visibility.memory.payload);
        for (uint32_t i=0; i<plan.colors; ++i) {
            const auto *colorBo = i<2 ? (i ? first.secondary() : first.write)
                                      : scope.attachments[PassAttachments::extraColor(i)];
            buffer(Kind::Color,i,0,colorBo);
            if (plan.resolveMask & (1u<<i)) buffer(Kind::Resolve,i,0,scope.attachments[PassAttachments::resolve(i)]);
        }
        if (depth) buffer(Kind::Depth,0,0,scope.attachments[PassAttachments::depth]);
        if (stencil) buffer(Kind::Stencil,0,0,scope.attachments[PassAttachments::stencil]);
        for (size_t i=0; i<count && !ranges.truncated; ++i) {
            const auto &a = items[i].access;
            const auto &reads = *a.additional;
            for (unsigned j=0; j<reads.gpuCount && !ranges.truncated; ++j)
                buffer(Kind::GpuRead,j,i,reads.gpuReads[j]);
            for (unsigned j=0; j<reads.textures.size() && !ranges.truncated; ++j)
                buffer(Kind::Texture,j,i,reads.textures[j]);
            for (auto *shader : {a.program,a.fragment}) {
                const auto it = owner.programs_.find(shader);
                if (it!=owner.programs_.end()) record(Kind::Program,shader==a.fragment,i,it->second,0);
            }
        }
        if (timing.count != previousSamples)
            record(Kind::Scratch,0,0,timing.page,16 * timing.count);
        if (sharedUsed > sharedTable.used)
            record(Kind::Descriptor,0,0,sharedTable.slot,sharedUsed);
        for (size_t j=firstPage; j<stage.live.size() && !ranges.truncated; ++j) {
            const auto &page = stage.live[j];
            if (page.slot==commands || page.slot==timing.page || page.slot->mapping.gpuAddr==vsc.base) continue;
            record(page.descriptorTable ? Kind::Descriptor : page.transientWritable ? Kind::Scratch : Kind::Temporary,
                   unsigned(j-firstPage+1),0,page.slot,0);
        }
        entry.targetWords = stream.draws && stream.prefix > stream.targetsBegin
            ? uint32_t(stream.prefix - stream.targetsBegin) : 0u;
        // Replay cannot reconstruct the original pixels of a LOAD pass.
        // Require a full clear of every color target and no external handoff
        // until completion. Batch::run separately checks the command order.
        entry.hasFallback = !stage.scanout && !queries && !hasStorage && !gpuUniforms &&
            !fetchMask && !probe.measure && !plan.resolveMask && !plan.loadMask &&
            plan.colors == pass.count && plan.clearMask == (1u << pass.count) - 1u;
        for (uint32_t i = 0; entry.hasFallback && i < pass.count; ++i) {
            const auto *target = i < 2 ? (i ? first.secondary() : first.write)
                                      : scope.attachments[PassAttachments::extraColor(i)];
            entry.hasFallback = target && target->storage_ && !target->storage_->surface &&
                !target->storage_->heapHold && !target->storage_->slab &&
                !target->storage_->ubwcCompanion && !pass.attachments[i].memoryless;
        }
    }
#endif
    return tileStatus;
}

IOReturn NativeDraw::mipmaps(Session::Batch &batch, const Buffer &buffer, const a8xx::ImageSpec &image)
{
    auto &s = batch.owner_;
    if (!draw::supportedDevice(s.device_) || buffer.owner_.get() != &s || !buffer.storage_ ||
        buffer.storage_->privateImage != (image.placement != a8xx::Placement::Linear) ||
        buffer.storage_->surface || image.viewLevels < 2)
        return batch.reject(kIOReturnBadArgument);
    return batch.record({Session::Batch::Engine::A2D,&buffer,nullptr,&buffer,nullptr,nullptr}, {},
        [&buffer,image](auto &storage, auto &ib, NativeRenderStream *) -> IOReturn {
            constexpr unsigned capacity = uint32_t(sm8850gpu::context::blitPrefix.size()) + 1024u;
            Allocation *bo = nullptr;
            if (auto e = storage.allocate(capacity*sizeof(uint32_t),bo)) return e;
            auto *data = static_cast<uint32_t *>(bo->address);
            const auto &prefix = sm8850gpu::context::blitPrefix;
            std::copy(prefix.begin(),prefix.end(),data);
            uint32_t used = prefix.size();
            const auto &mapped = buffer.storage_->mapping;
            if (buffer.length_ > mapped.bytes || !a8xx::emitMipmaps(image,mapped.gpuAddr,buffer.length_,
                                                                  data,capacity,used))
                return kIOReturnBadArgument;
            ib = {bo->mapping.handle,bo->mapping.gpuAddr,size_t(used)*sizeof(uint32_t)};
            return kIOReturnSuccess;
        });
}

IOReturn NativeDraw::copyRegion(Session::Batch &batch, const Buffer &from, const Buffer &to,
                                a8xx::ImageRegion src, a8xx::ImageRegion dst)
{
    const auto &s = batch.owner_;
    auto valid = [&](const Buffer &b, const a8xx::ImageSpec &image) {
        return b.owner_.get() == &s && b.storage_ &&
               (b.privateImageLayout() || b.storage_->ubwcCompanion) ==
                   (image.placement != a8xx::Placement::Linear);
    };
    if (!draw::supportedDevice(s.device_) || !valid(from,src.image) || !valid(to,dst.image) ||
        (!from.storage_->privateImage && !to.storage_->privateImage && !to.storage_->ubwcCompanion))
        return batch.reject(kIOReturnBadArgument);
    const bool alias = from.storage_ == to.storage_;
    return batch.record({Session::Batch::Engine::A2D,&from,nullptr,&to,nullptr,nullptr}, {},
        [&from,&to,src,dst,alias](auto &stage, auto &ib, NativeRenderStream *) -> IOReturn {
            const auto capacity = a8xx::imageCopyCapacity(dst);
            if (!capacity || capacity > sm8850gpu::blit::maxIBWords) return kIOReturnBadArgument;
            Allocation *bo = nullptr;
            if (auto error = stage.allocate(capacity*sizeof(uint32_t),bo)) return error;
            auto *data = static_cast<uint32_t *>(bo->address);
            const auto &prefix = sm8850gpu::context::blitPrefix;
            std::copy(prefix.begin(),prefix.end(),data);
            uint32_t used = prefix.size();
            a8xx::Allocation source{from.storage_->mapping.gpuAddr,from.length_};
            a8xx::Allocation dest{to.storage_->mapping.gpuAddr,to.length_};
            auto region = src;
            auto target = dst;
            auto slicePlane = [](a8xx::ImageRegion &r, const Buffer &buf, a8xx::Allocation &alloc) {
                if (r.buffer || r.image.placement != a8xx::Placement::Tiled || !r.image.offset) return true;
                if (r.image.levels != 1 || r.image.baseLevel || (r.image.offset & 4095) ||
                    r.image.offset >= buf.length_ || r.image.offset >= alloc.bytes) return false;
                alloc.base += r.image.offset;
                alloc.bytes -= r.image.offset;
                r.image.offset = 0;
                return true;
            };
            if (!slicePlane(region, from, source) || !slicePlane(target, to, dest))
                return kIOReturnBadArgument;
            if (alias) {
                // Snapshot the source before an overlapping write. Even disjoint
                // rectangles may share a UBWC block.
                const auto width = region.area.width, height = region.area.height;
                a8xx::ImageRegion tmp{{region.image.format,a8xx::Placement::Tiled,width,height,region.image.usage},
                                      {0,0,width,height}};
                if (region.buffer && target.buffer) tmp.image.usage = a8xx::Color;
                tmp.image.viewLevels = 1;
                a8xx::ImageLayout layout{};
                if (!a8xx::layoutImage(tmp.image,layout)) return kIOReturnBadArgument;
                Allocation *scratch = nullptr;
                if (auto error = stage.allocate(layout.bytes,scratch,false,Session::Placement::PrivateImage))
                    return error;
                const a8xx::Allocation mid{scratch->mapping.gpuAddr,scratch->mapping.bytes};
                if (!a8xx::emitImageCopy(region,source,tmp,mid,data,capacity,used)) return kIOReturnBadArgument;
                source = mid;
                region = tmp;
            }
            if (!a8xx::emitImageCopy(region,source,target,dest,data,capacity,used)) return kIOReturnBadArgument;
            ib = {bo->mapping.handle,bo->mapping.gpuAddr,size_t(used)*sizeof(uint32_t)};
            return kIOReturnSuccess;
        });
}

IOReturn NativeDraw::copyLevels(Session::Batch &batch, const Buffer &from, const Buffer &to,
                                a8xx::ImageSpec src, a8xx::ImageSpec dst,
                                uint32_t srcBase, uint32_t dstBase, uint32_t levelCount)
{
    const auto &session = batch.owner_;
    auto valid = [&](const Buffer &b, const a8xx::ImageSpec &image) {
        return b.owner_.get() == &session && b.storage_ &&
               b.storage_->privateImage == (image.placement != a8xx::Placement::Linear);
    };
    if (!draw::supportedDevice(session.device_) || !valid(from, src) || !valid(to, dst) ||
        from.storage_ == to.storage_ || (!from.storage_->privateImage && !to.storage_->privateImage) ||
        !levelCount || src.levels > 15 || dst.levels > 15 ||
        srcBase > src.levels || levelCount > src.levels - srcBase ||
        dstBase > dst.levels || levelCount > dst.levels - dstBase)
        return batch.reject(kIOReturnBadArgument);
    for (uint32_t i = 0; i < levelCount; ++i) {
        const uint32_t sl = srcBase + i, dl = dstBase + i;
        if (std::max(1u, src.width >> sl) != std::max(1u, dst.width >> dl) ||
            std::max(1u, src.height >> sl) != std::max(1u, dst.height >> dl))
            return batch.reject(kIOReturnBadArgument);
    }
    return batch.record({Session::Batch::Engine::A2D, &from, nullptr, &to, nullptr, nullptr}, {},
        [&from, &to, src, dst, srcBase, dstBase, levelCount](auto &stage, auto &ib, NativeRenderStream *) -> IOReturn {
            const auto &prefix = sm8850gpu::context::blitPrefix;
            const bool srcBuffer = src.placement == a8xx::Placement::Linear && src.levels == 1;
            const bool dstBuffer = dst.placement == a8xx::Placement::Linear && dst.levels == 1;
            uint64_t cap64 = uint64_t(prefix.size());
            for (uint32_t i = 0; i < levelCount; ++i) {
                auto d = dst;
                d.baseLevel = dstBase + i;
                d.viewLevels = 1;
                const uint32_t lw = std::max(1u, d.width >> d.baseLevel);
                const uint32_t lh = std::max(1u, d.height >> d.baseLevel);
                const auto perLevel = a8xx::imageCopyCapacity({d, {0, 0, lw, lh}, dstBuffer});
                if (!perLevel) return kIOReturnBadArgument;
                cap64 += perLevel;
            }
            if (cap64 > sm8850gpu::blit::maxIBWords) return kIOReturnBadArgument;
            const uint32_t capacity = uint32_t(cap64);
            Allocation *bo = nullptr;
            if (auto error = stage.allocate(capacity * sizeof(uint32_t), bo)) return error;
            auto *data = static_cast<uint32_t *>(bo->address);
            std::copy(prefix.begin(), prefix.end(), data);
            uint32_t used = uint32_t(prefix.size());
            const a8xx::Allocation source{from.storage_->mapping.gpuAddr, from.length_};
            const a8xx::Allocation dest{to.storage_->mapping.gpuAddr, to.length_};
            for (uint32_t i = 0; i < levelCount; ++i) {
                auto s = src, d = dst;
                s.baseLevel = srcBase + i;
                s.viewLevels = 1;
                d.baseLevel = dstBase + i;
                d.viewLevels = 1;
                const uint32_t lw = std::max(1u, s.width >> s.baseLevel);
                const uint32_t lh = std::max(1u, s.height >> s.baseLevel);
                if (lw != std::max(1u, d.width >> d.baseLevel) || lh != std::max(1u, d.height >> d.baseLevel))
                    return kIOReturnBadArgument;
                const a8xx::Rect area{0, 0, lw, lh};
                if (!a8xx::emitImageCopy({s, area, srcBuffer}, source, {d, area, dstBuffer}, dest, data, capacity, used))
                    return kIOReturnBadArgument;
            }
            ib = {bo->mapping.handle, bo->mapping.gpuAddr, size_t(used) * sizeof(uint32_t)};
            return kIOReturnSuccess;
        });
}

IOReturn NativeDraw::copyImage(Session::Batch &batch, const Buffer &from, const Buffer &to,
                               const a8xx::ImageSpec &src, const a8xx::ImageSpec &dst, a8xx::Rect area)
{
    auto &s = batch.owner_;
    auto valid = [&](const Buffer &b, const a8xx::ImageSpec &image) {
        a8xx::ImageLayout layout{};
        return b.owner_.get() == &s && b.storage_ && b.storage_->privateImage ==
            (image.placement != a8xx::Placement::Linear) && a8xx::layoutImage(image, layout) &&
            layout.bytes <= b.length_;
    };
    if (&from == &to || !valid(from, src) || !valid(to, dst) || !draw::supportedDevice(s.device_) ||
        (!from.storage_->privateImage && !to.storage_->privateImage) || src.width != dst.width ||
        src.height != dst.height || src.format != dst.format || src.samples != 1 || dst.samples != 1)
        return batch.reject(kIOReturnBadArgument);

    a8xx::Pass pass{};
    pass.count = 1;
    pass.size = {src.width, src.height};
    pass.area = area;
    pass.attachments[0] = {src, a8xx::LoadOp::Load, a8xx::StoreOp::Store};
    a8xx::ImageLayout layout{};
    if (!a8xx::layoutImage(src,layout)) return batch.reject(kIOReturnBadArgument);
    pass.mode = layout.compressed ? a8xx::RenderMode::GmemCompressed : a8xx::RenderMode::Gmem;
    a8xx::PassPlan plan{};
    if (!a8xx::planPass(pass,plan)) return batch.reject(kIOReturnUnsupported);
    const auto cap = a8xx::gmemCapacity(pass,plan,&dst);
    if (!cap) return batch.reject(kIOReturnUnsupported);
    Session::Batch::Access access{Session::Batch::Engine::Draw, &from, nullptr, &to, nullptr, nullptr};
    access.storedColorMask=1;
    return batch.record(access, {},
        [&from, &to, pass, dst, cap](auto &storage, auto &ib, NativeRenderStream *) -> IOReturn {
            constexpr uint32_t head = sm8850gpu::context::commonWords;
            const auto total = head + cap;
            Allocation *bo = nullptr;
            if (auto e = storage.allocate(4 * total, bo)) return e;
            auto *data = static_cast<uint32_t *>(bo->address);
            std::memcpy(data, sm8850gpu::context::prefix.data(), head * 4);
            const auto &a = from.storage_->mapping, &b = to.storage_->mapping;
            a8xx::RenderTargets targets{};
            targets.color[0] = {a.gpuAddr, a.bytes};
            const a8xx::StoreTarget destination{dst, {b.gpuAddr, b.bytes}};
            const auto &m = bo->mapping;
            auto used = head;
            if (!a8xx::emitGmem(pass, targets, {m.gpuAddr,m.bytes,total,0}, data, used, &destination))
                return kIOReturnBadArgument;
            ib = {m.handle, m.gpuAddr, size_t(used) * 4};
            return kIOReturnSuccess;
        });
}

#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_ICON_TRACE_TEST)
namespace icontrace {
static bool traced(const Allocation *a)
{
    return a && a->surface && a->surface->iconResource.serial;
}
static unsigned input(air::TextureFormat f)
{
    using T = air::TextureFormat;
    if (f == T::A8Unorm || f == T::R8Unorm || f == T::R8Snorm || f == T::R8Unorm_sRGB || f == T::RG8Unorm) return Sample | Mask;
    return f == T::RGBA16Float ? Sample | HalfColor : Sample;
}
template<class Pass>
static unsigned output(const Pass &p, unsigned w, unsigned h)
{
    const auto &dst = p.blend.targets[0];
    unsigned bits = Draw | ((dst.mask & 8) ? AlphaWrite : AlphaBlocked);
    if (dst.enabled) bits |= Blend;
    if (p.tests.stencil) bits |= Stencil;
    if (p.tests.compare != a8xx::Compare::Always || p.tests.bounded()) bits |= Depth;
    if (p.tests.discard) bits |= Discard;
    const auto x = w / 2, y = h / 2;
    if (p.scissor) {
        const auto &s = *p.scissor;
        if (x < s.x || y < s.y || x - s.x >= s.width || y - s.y >= s.height) bits |= ScissorOutside;
    }
    const auto &r = p.raster;
    if (r.width && (x + .5f < r.x || y + .5f < r.y || x + .5f >= r.x + r.width ||
                    y + .5f >= r.y + r.height)) bits |= ViewportOutside;
    if (p.scope) {
        const auto &a = p.scope->pass.attachments[0];
        if (a.load == a8xx::LoadOp::Load) bits |= Load;
        if (a.load == a8xx::LoadOp::Clear) bits |= ClearLoad;
        if (a.store == a8xx::StoreOp::Store) bits |= Store;
    }
    return bits;
}
} // namespace icontrace
#endif

static uint16_t storedColorMask(const RenderToken &scope)
{
    using namespace a8xx;
    static_assert(maxColorTargets<=8);
    if (!scope) return 0;
    uint16_t bits=0;
    const auto &p=scope->pass;
    for (unsigned i=0;i<p.count && i<maxColorTargets;++i) {
        const auto &a=p.attachments[i];
        if (a.image.usage!=Color) continue;
        if (!a.memoryless && a.image.samples==1 && a.store==StoreOp::Store)
            bits|=1u<<i;
        if ((a.store==StoreOp::Resolve || a.store==StoreOp::StoreAndResolve) &&
            a.resolve.usage==Color && a.resolve.samples==1 && scope->attachments[PassAttachments::resolve(i)])
            bits|=0x100u<<i;
    }
    return bits;
}

static uint8_t fullOverwriteColorMask(const RenderToken &scope)
{
    using namespace a8xx;
    if (!scope) return 0;
    const auto &p = scope->pass;
    if (p.area.width && (p.area.x || p.area.y || p.area.width != p.size.width || p.area.height != p.size.height))
        return 0;
    uint8_t bits = 0;
    for (unsigned i = 0; i < p.count && i < maxColorTargets; ++i) {
        const auto &a = p.attachments[i];
        if (a.image.usage != Color || a.memoryless || a.image.samples != 1) continue;
        if (a.load == LoadOp::Clear || a.load == LoadOp::DontCare) bits |= uint8_t(1u << i);
    }
    return bits;
}

static bool privateColorStore(const RenderToken &scope, const std::optional<a8xx::Rect> &clip = {})
{
    using namespace a8xx;
    if (!scope || scope->pass.count!=1 || storedColorMask(scope)!=1) return false;
    const auto &p = scope->pass;
    if (clip && (clip->x || clip->y || clip->width != p.size.width || clip->height != p.size.height))
        return false;
    const auto &a = p.attachments[0];
    return (p.mode == RenderMode::GmemCompressed || p.mode == RenderMode::Gmem) &&
           !p.area.width && !p.area.height && !p.destinationReadMask &&
           a.image.placement != Placement::Linear && a.load != LoadOp::DontCare;
}

IOReturn NativeDraw::clear(Session::Batch &batch, const RenderToken &scope, const Buffer &target,
                          const Buffer *secondary)
{
    if (!scope || target.owner_.get() != &batch.owner_ ||
        (secondary && (secondary == &target || secondary->owner_.get() != &batch.owner_)) ||
        !draw::supportedDevice(batch.owner_.device_))
        return batch.reject(kIOReturnBadArgument);
    try {
        Session::Batch::Item item{};
        item.access = {Session::Batch::Engine::Draw, nullptr, nullptr, &target, nullptr, nullptr};
        if (secondary) {
            auto &accessRef = batch.allocateDrawAccess();
            accessRef.secondary = secondary;
            item.access.additional = std::shared_ptr<const Session::Batch::DrawAccess>(
                std::shared_ptr<void>{}, &accessRef);
        }
        item.group = group;
        item.scope = scope;
        item.access.attachments = &scope->attachments;
        item.access.storedColorMask = storedColorMask(scope);
        item.access.fullOverwriteMask = fullOverwriteColorMask(scope);
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_ICON_TRACE_TEST)
        if (icontrace::traced(target.storage_)) item.access.iconState = icontrace::Clear;
#endif
        item.access.privateColorStore = privateColorStore(scope);
        const auto &a = scope->pass.attachments[0];
        if ((a.image.format == a8xx::Format::BGRA8Unorm || a.image.format == a8xx::Format::BGRA8Unorm_sRGB) &&
            a.image.placement == a8xx::Placement::Linear &&
            a.load == a8xx::LoadOp::Clear && a.store == a8xx::StoreOp::Store)
            item.draw = {target.storage_, 0, a.image.width, a.image.height, a.image.rowBytes};
        return batch.add(std::move(item));
    } catch (const std::bad_alloc &) {
        return batch.reject(kIOReturnNoMemory);
    }
}

bool NativeDraw::supports(const air::Shader &vs, const air::Shader &fs)
{
    return vs.connects(fs) && (fs.fragmentTexture().enabled() ?
        draw::supportsFragment(vs.binary(), fs) : draw::supports(vs.binary(), fs.binary()));
}

IOReturn NativeDraw::execute(Session &s, const air::Shader &vs, const air::Shader &fs,
                             const Pass &p, uint64_t timeoutNs, Completion &done, SubmissionNotice notice)
{
    done = {};
    Session::Batch batch(s, Session::Programs::OneShot);
    if (auto error = append(batch, vs, fs, p)) return error;
    return batch.execute(timeoutNs, done, notice);
}

IOReturn NativeDraw::append(Session::Batch &batch, const air::Shader &vs, const air::Shader &fs,
                            const Pass &p)
{
    auto &s = batch.owner_;
    const bool id = vs.binary().vertex_id_reg != XMETAL_IR3_NO_REG;
    if (p.color.owner_.get() != &s || p.vertices == &p.color ||
        (!p.color.storage_ && (!p.scope || !p.scope->pass.attachments[0].memoryless)) ||
        (p.vertices && (p.vertices->owner_.get() != &s || !p.vertices->storage_)) || id == bool(p.vertices) ||
        (id && (p.first || p.offset)) || (p.triangleStrip && !id))
        return batch.reject(kIOReturnBadArgument);
    const auto format = p.format;
    if (!air::renderableTexture(format) || !supports(vs, fs) || !draw::supportedDevice(s.device_))
        return batch.reject(kIOReturnUnsupported);
    const auto &f = p.fragment;
    const auto &layout = fs.fragmentTexture();
    if (layout.enabled()) {
        if (!f.source || !f.source->storage_ || f.source->owner_.get() != &s || f.source == &p.color || f.source == p.vertices ||
            f.index != layout.textureIndex || f.levelIndex != layout.levelBufferIndex ||
            !(f.usage & 1) || (f.usage & ~3u) || f.width < p.width || f.height < p.height)
            return batch.reject(kIOReturnBadArgument);
        if (f.levelBuffer) {
            if (!f.levelBuffer->storage_ || f.levelBuffer->owner_.get() != &s || f.levelBuffer == &p.color || f.levelBuffer == f.source ||
                f.immediate.index() != UINT32_MAX || (f.levelOffset & 3) ||
                f.levelOffset > f.levelBuffer->length_ || f.levelBuffer->length_ - f.levelOffset < 4)
                return batch.reject(kIOReturnBadArgument);
        } else if (f.levelOffset || f.immediate.index() != f.levelIndex || f.immediate.value()) {
            return batch.reject(kIOReturnBadArgument);
        }
    } else if (f.source || f.levelBuffer || f.immediate.index() != UINT32_MAX) {
        return batch.reject(kIOReturnBadArgument);
    }
    Session::DrawReceipt receipt{};
    if (draw::bgra(p.format) && p.color.storage_ && !p.color.storage_->privateImage &&
        (!p.scope || p.scope->pass.attachments[0].store == a8xx::StoreOp::Store))
        receipt = {p.color.storage_, 0, p.width, p.height, p.pitch};
    Session::Batch::Access access{Session::Batch::Engine::Draw, p.vertices, f.source, &p.color, &vs, &fs, f.levelBuffer};
    if (p.scope) access.attachments = &p.scope->attachments;
    access.order = p.tests.order();
    access.testOrder = p.tests.testOrder();
    access.depthBiasOrClamp = p.tests.depthBiasOrClamp || p.raster.bias != 0.0f || p.raster.slope != 0.0f || p.raster.clamp;
    access.writesStencil = p.tests.writesStencil();
    if (access.depthBiasOrClamp) access.order = access.testOrder = a8xx::DepthOrder::None;
    access.dynamicRaster = p.raster.dynamic();
    access.dynamicBlend = p.blend.active();
    access.inPassBarrier = p.inPassBarrier;
    access.query = p.query;
    access.destinationReads = uint8_t(p.blend.destinationReads());
    access.storedColorMask = storedColorMask(p.scope);
    access.fullOverwriteMask = fullOverwriteColorMask(p.scope);
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_ICON_TRACE_TEST)
    if (icontrace::traced(p.color.storage_)) {
        access.iconState = icontrace::output(p,p.width,p.height);
        if (f.source) access.iconState |= icontrace::input(f.format);
    }
#endif
    access.privateColorStore = !access.destinationReads && privateColorStore(p.scope,p.scissor);
    if ((access.dynamicRaster || access.dynamicBlend) && !p.scope) return batch.reject(kIOReturnBadArgument);
#if XMETAL_ESTIMATED_FRAGMENTS
    if (p.scope && p.triangleStrip) access.estimatedFragments = p.scope->estimate(p.scissor);
#endif
    return batch.record(access, receipt,
        [&s, &vs, &fs, p, format](auto &storage, auto &ib, NativeRenderStream *stream) -> IOReturn {
            // VS, PS and IB are separate read-only GPU allocations. Only the actual
            // instruction and packet counts go to the command processor.
            const auto &f = p.fragment;
            draw::FragmentCommands image{};
            auto level = f.immediate;
            // Inline bytes belong to this draw. A bound buffer remains live and
            // can be updated until commit. No CPU pointer escapes the VM lock.
            if (f.levelBuffer &&
                (!level.capture(f.levelIndex, f.levelBuffer->contents(), f.levelBuffer->length_, f.levelOffset) ||
                 level.value())) return kIOReturnBadArgument;
            const size_t lengths[] = {vs.binary().code_bytes, fs.binary().code_bytes, sm8850gpu::blit::pageBytes};
            Allocation *stage[3]{};
            if (auto error = storage.program(vs, stage[0])) return error;
            if (auto error = storage.program(fs, stage[1])) return error;
            if (stream) stage[2] = &stream->bo;
            else if (auto error = storage.allocate(lengths[2], stage[2])) return error;
            auto code = [&](unsigned i) { return draw::Mapping{&s, stage[i]->mapping, lengths[i], 1}; };
            auto data = [&](const Buffer &b) { return draw::Mapping{&s, b.storage_->mapping, b.length_, 3}; };
            const bool transient = !p.color.storage_;
            if (transient && !stream) return kIOReturnBadArgument;
            const draw::Draw call{s.device_.chip_id, &s, s.device_.va_start, s.device_.va_size,
                                   code(0), code(1), code(2), p.vertices ? data(*p.vertices) : draw::Mapping{},
                                   transient ? draw::Mapping{} : data(p.color), p.offset, 0, p.first,
                                   p.triangleStrip ? 4u : p.triangleVertices, 1,
                                   p.width, p.height, p.pitch, format, draw::Load::Load, draw::Store::Store,
                                   p.triangleStrip ? draw::Primitive::TriangleStrip : draw::Primitive::Triangles};
            if (f.source) {
                storage.beginDraw();
                Allocation *descriptors = nullptr;
                uint32_t fragmentOffset = 0;
                if (auto error = storage.fragmentDescriptors(sizeof(image.descriptors), descriptors, fragmentOffset))
                    return error;
                const auto source = data(*f.source);
                const bool privateColor = f.source->storage_->privateImage;
                const draw::FragmentBinding binding{
                    {&s, descriptors->mapping, sizeof(image.descriptors), 1}, source,
                    {f.index, f.format, f.usage, f.width, f.height, 1, 1, 1,
                     source.bo.handle, source.bo.gpuAddr, source.bo.bytes, f.textureOffset, f.pitch, !privateColor, {}, f.swizzle},
                    level, call.color.bo.handle, call.vertices.bo.handle, privateColor};
                if (draw::planCommands(vs.binary(), fs, call, binding, image, transient, fragmentOffset) != draw::Status::Ok)
                    return kIOReturnBadArgument;
                std::memcpy(static_cast<uint8_t *>(descriptors->address) + fragmentOffset,
                            image.descriptors.data(), sizeof(image.descriptors));
            } else if (draw::planCommands(vs.binary(), fs.binary(), call, image, transient) != draw::Status::Ok) {
                return kIOReturnBadArgument;
            }
            if (!image.words || image.words > image.commands.size()) return kIOReturnBadArgument;
            if (stream) return stream->append(image, {p.width,p.height}, p.scissor, p.tests, p.raster, p.blend,
                                              p.inPassBarrier);
            if (p.scissor && !NativeRenderStream::clip(image, {p.width,p.height}, *p.scissor))
                return kIOReturnBadArgument;
            const size_t commandBytes = image.words * sizeof(uint32_t);
            if (commandBytes > stage[2]->mapping.bytes) return kIOReturnNoSpace;
            std::memcpy(stage[2]->address, image.commands.data(), commandBytes);
            ib = {stage[2]->mapping.handle, stage[2]->mapping.gpuAddr, commandBytes};
            storage.rootSpace = {stage[2], lengths[2]};
            return kIOReturnSuccess;
        }, p.scope, group);
}
#include "NativeTransformed.inc"
} // namespace xmetal::driver
