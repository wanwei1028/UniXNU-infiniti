// SPDX-License-Identifier: BSD-2-Clause-Patent
namespace {
class ControlVariants final : public std::enable_shared_from_this<ControlVariants> {
    using Key = std::vector<air::v2::ControlByte>;
    struct Slot {
        Key key;
        LiveProgram program;
        std::atomic<bool> keyReady{false};
        std::atomic<bool> programReady{false};
    };
    xMetalFunction *function_;
    LiveProgram vertex_, fragment_;
    geometry::VertexLayout layout_;
    std::mutex mutex_;
    Key mask_;
    std::atomic<bool> maskReady_{false};
    std::atomic<size_t> slotCount_{0};
    std::array<Slot, 16> slots_;

    static dispatch_queue_t workerQueue()
    {
        static dispatch_queue_t q = dispatch_queue_create("org.unixnu.xmetal.controls",
            dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0));
        return q;
    }

    LiveProgram compile(const Key &key) const
    {
        auto built = std::make_shared<ProgramSet>();
        const auto *variant = function_.variant;
        const air::ConstantAssignments empty;
        std::string error;
        Key folded;
        built->primary = function_.library.catalog->compileControlledFragment(function_.device.chipID,
            function_.entryName.UTF8String, variant ? variant->bindings : empty, key, folded, error,
            vertex_->primary->interpolated().pointSize);
        if (!built->primary) return {};
        const auto &original = fragment_->primary->interpolated();
        const auto &layout = built->primary->interpolated();
        geometry::Pipeline link{};
        if (layout.sampleCount() > original.sampleCount() ||
            layout.storageIndex != original.storageIndex ||
            layout.packedStorageIndex != original.packedStorageIndex ||
            layout.unsignedTargets != original.unsignedTargets ||
            layout.writesDepth != original.writesDepth ||
            (built->primary->binary().has_kill && !fragment_->primary->binary().has_kill) ||
            (layout.framebufferMask & ~original.framebufferMask) ||
            (layout.byteBufferIndex != UINT8_MAX && layout.byteBufferIndex != original.byteBufferIndex) ||
            (layout.lookupIndex != UINT32_MAX && (layout.lookupIndex != original.lookupIndex ||
                layout.lookupBytes > original.lookupBytes || layout.immutableLookup!=original.immutableLookup)) ||
            !geometry::link(*vertex_->primary, *built->primary, layout_, link) ||
            built->primary->binary().output_count != fragment_->primary->binary().output_count ||
            link.targetCount != fragment_->primary->binary().output_count - unsigned(original.writesDepth)) return {};
        for (unsigned i=0;i<layout.extraReads.size();++i) {
            const auto &r=layout.extraReads[i], &base=original.extraReads[i];
            if (r.enabled() && (r.index!=base.index || r.shift!=base.shift)) return {};
        }
        auto source=[](const auto &stage,unsigned sample) {
            for (const auto &a:stage.argumentTextures)
                if (a.sample==sample) return std::make_pair(a.buffer,a.offset);
            return std::make_pair(UINT32_MAX,UINT32_MAX);
        };
        for (unsigned i = 0; i < layout.sampleCount(); ++i) {
            const auto s = layout.sample(i);
            bool found = false;
            for (unsigned j = 0; j < original.sampleCount(); ++j) {
                const auto prev = original.sample(j);
                if (s.textureIndex == prev.textureIndex && s.samplerIndex == prev.samplerIndex &&
                    s.shape==prev.shape && source(layout,i)==source(original,j) &&
                    bool(layout.sparseFeedback&(1u<<i))==bool(original.sparseFeedback&(1u<<j)) &&
                    bool(layout.oneDimensionalTextures&(1u<<i))==bool(original.oneDimensionalTextures&(1u<<j)) &&
                    bool(layout.unsignedTextures & (1u<<i))==bool(original.unsignedTextures & (1u<<j)) &&
                    s.inlineSampler.enabled == prev.inlineSampler.enabled && s.halfTexel == prev.halfTexel)
                    found = true;
            }
            if (!found) return {};
        }
        for (unsigned i = 0; i < fragment_->primary->binary().output_count; ++i) {
            const auto &a = built->primary->binary().outputs[i], &b = fragment_->primary->binary().outputs[i];
            if (a.slot != b.slot || a.mask != b.mask) return {};
        }
        for (const auto &u : layout.buffers) {
            const auto &before = original.buffers;
            if (std::none_of(before.begin(), before.end(), [&](const auto &b) {
                    return b.index == u.index && b.bytes >= u.bytes && u.alignment && b.alignment &&
                           b.alignment % u.alignment == 0;
                })) return {};
        }
        built->directGraphics = true;
        if (built->prepare(function_.device.session)) return {};
        return built;
    }

public:
    ControlVariants(xMetalFunction *function, LiveProgram vs, LiveProgram fs, const geometry::VertexLayout &layout)
        : function_(function), vertex_(std::move(vs)), fragment_(std::move(fs)), layout_(layout),
          mask_(fragment_->controls), maskReady_(!mask_.empty()) {}

    void startAnalysisAsync()
    {
        if (fragment_->controlsAnalyzed || maskReady_.load(std::memory_order_acquire)) return;
        auto weak = weak_from_this();
        dispatch_async(workerQueue(), ^{
            @autoreleasepool {
                auto cache = weak.lock();
                if (!cache) return;
                try {
                    const auto *variant = cache->function_.variant;
                    const air::ConstantAssignments empty;
                    std::string error;
                    Key analyzed;
                    auto probed = cache->function_.library.catalog->compileControlledFragment(
                        cache->function_.device.chipID, cache->function_.entryName.UTF8String,
                        variant ? variant->bindings : empty, {}, analyzed, error,
                        cache->vertex_->primary->interpolated().pointSize);
                    if (probed && !analyzed.empty()) {
                        std::lock_guard<std::mutex> lock(cache->mutex_);
                        if (cache->mask_.empty()) {
                            cache->mask_ = std::move(analyzed);
                            cache->maskReady_.store(true, std::memory_order_release);
                        }
                    }
                } catch (const std::bad_alloc &) {}
            }
        });
    }

    uint64_t allocatedSize()
    {
        std::lock_guard<std::mutex> guard(mutex_);
        uint64_t bytes = 0;
        for (const auto &slot : slots_) if (slot.program) bytes += slot.program->allocatedSize();
        return bytes;
    }

    LiveProgram select(const CapturedData (&bytes)[31])
    {
        if (!maskReady_.load(std::memory_order_acquire)) return {};
        const auto &mask = mask_;
        if (mask.empty()) return {};
        for (const auto &b : mask)
            if (b.index >= 31 || !bytes[b.index] || b.offset >= bytes[b.index]->size()) return {};
        const size_t seen = slotCount_.load(std::memory_order_acquire);
        for (size_t i = 0; i < seen; ++i) {
            auto &slot = slots_[i];
            if (!slot.keyReady.load(std::memory_order_acquire)) break;
            if (std::all_of(slot.key.begin(), slot.key.end(), [&](const auto &b) {
                    return b.value == bytes[b.index]->data()[b.offset];
                })) {
                return slot.programReady.load(std::memory_order_acquire) ? slot.program : LiveProgram{};
            }
        }
        if (seen == slots_.size()) return {};
        std::lock_guard<std::mutex> guard(mutex_);
        const size_t count = slotCount_.load(std::memory_order_relaxed);
        for (size_t i = 0; i < count; ++i) {
            auto &slot = slots_[i];
            if (std::all_of(slot.key.begin(), slot.key.end(), [&](const auto &b) {
                    return b.value == bytes[b.index]->data()[b.offset];
                })) {
                return slot.programReady.load(std::memory_order_acquire) ? slot.program : LiveProgram{};
            }
        }
        if (count == slots_.size()) return {};
        Key captured;
        try {
            if (!air::v2::captureControls(mask, bytes, captured) || captured.empty()) return {};
        } catch (const std::bad_alloc &) { return {}; }
        auto *entry = &slots_[count];
        entry->key = std::move(captured);
        entry->keyReady.store(true, std::memory_order_release);
        slotCount_.store(count + 1, std::memory_order_release);
        // Publish only fully linked, resident code. Pending and failed keys use the base PSO.
        auto weak = weak_from_this();
        dispatch_async(workerQueue(), ^{
            @autoreleasepool {
                auto cache = weak.lock();
                if (!cache) return;
                try {
                    auto program = cache->compile(entry->key);
                    std::lock_guard<std::mutex> lock(cache->mutex_);
                    entry->program = std::move(program);
                    entry->programReady.store(true, std::memory_order_release);
                } catch (const std::bad_alloc &) {
                    std::lock_guard<std::mutex> lock(cache->mutex_);
                    entry->programReady.store(true, std::memory_order_release);
                }
            }
        });
        return {};
    }
};
}
