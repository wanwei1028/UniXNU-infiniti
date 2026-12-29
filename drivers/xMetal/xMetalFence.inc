// SPDX-License-Identifier: BSD-2-Clause-Patent
// Included in xMetal.mm. A Metal fence names a version of real native GPU
// work, not a client-provided integer or a synthetic GPU buffer.
namespace {
struct FenceSignal {
    dispatch_group_t ready = dispatch_group_create();
    std::atomic<IOReturn> status{kIOReturnNotReady};
};
struct FenceIdentity {
    std::shared_ptr<FenceSignal> latest;
};
// Serializes publication across queues only. Never call client code or
// enter the session while this mutex is held.
std::mutex fencePublication;
}

@interface xMetalFence ()
- (instancetype)initWithDevice:(xMetalDevice *)device;
- (std::shared_ptr<FenceIdentity>)identity;
@end
@implementation xMetalFence {
    std::shared_ptr<FenceIdentity> _identity;
}
- (instancetype)initWithDevice:(xMetalDevice *)device
{
    if (!device || !(self = [super init])) return nil;
    try { _identity = std::make_shared<FenceIdentity>(); }
    catch (const std::bad_alloc &) { return nil; }
    _device = device;
    return self;
}
- (std::shared_ptr<FenceIdentity>)identity { return _identity; }
@end

@implementation xMetalDevice (EncoderFences)
- (xMetalFence *)newFence
{
    return self.session ? [[xMetalFence alloc] initWithDevice:self] : nil;
}
@end

namespace {
struct FencePoint {
    size_t operations = 0, copies = 0, encoder = 0;
};

struct FenceUse {
    __weak xMetalFence *object = nil;
    std::shared_ptr<FenceIdentity> identity;
    std::shared_ptr<FenceSignal> prior;
    size_t lastUpdate = 0;
    bool readsPrior = false;
};

struct FencePlan {
    std::vector<FenceUse> uses;
    std::vector<FencePoint> boundaries;
    std::shared_ptr<FenceSignal> update;

    IOReturn record(xMetalFence *fence, bool write, FencePoint start)
    {
        auto token = fence.identity;
        if (!token || !start.encoder) return kIOReturnBadArgument;
        auto it = std::find_if(uses.begin(), uses.end(), [&](const auto &u) { return u.identity == token; });
        if (it == uses.end()) {
            uses.emplace_back();
            it = uses.end() - 1;
            it->object = fence;
            it->identity = std::move(token);
        }
        if (write) {
            if (!update) update = std::make_shared<FenceSignal>();
            it->lastUpdate = start.encoder;
        } else if (it->lastUpdate == start.encoder) {
            // A wait after an update in the same encoder is illegal.
            return kIOReturnBadArgument;
        } else if (it->lastUpdate) {
            // A wait on a previous encoder in this command buffer is
            // satisfied by a real GPU receipt between nonempty segments.
            // Every earlier update covered by an existing prefix has
            // already retired. A repeated wait must not split the tail.
            if ((start.operations || start.copies) &&
                (boundaries.empty() || it->lastUpdate >= boundaries.back().encoder))
                boundaries.push_back(start);
        } else {
            it->readsPrior = true;
        }
        return kIOReturnSuccess;
    }

    // Called when a committed queue slot reaches the ready FIFO prefix.
    // Bind all versions atomically, before dispatching to independent
    // submission workers. Only earlier publications can become predecessors.
    dispatch_group_t publish(dispatch_group_t preceding)
    {
        if (update) dispatch_group_enter(update->ready);
        {
            std::lock_guard<std::mutex> guard(fencePublication);
            for (auto &use : uses) {
                use.prior = use.identity->latest;
                if (use.lastUpdate) use.identity->latest = update;
            }
        }
        dispatch_group_t gate = nil;
        auto await = [&](dispatch_group_t group) {
            if (!group || !dispatch_group_wait(group, DISPATCH_TIME_NOW)) return;
            if (!gate) gate = dispatch_group_create();
            auto target = gate;
            dispatch_group_enter(target);
            dispatch_group_notify(group, dispatch_get_global_queue(QOS_CLASS_DEFAULT,0), ^{
                dispatch_group_leave(target);
            });
        };
        await(preceding);
        for (const auto &use : uses) if (use.prior) await(use.prior->ready);
        return gate;
    }

    IOReturn validate() const
    {
        for (const auto &use : uses) {
            // A token can survive its wrapper in another command. It is
            // insufficient by itself for unretained-reference encoders.
            if (!use.object) return kIOReturnBadArgument;
            if (use.readsPrior) {
                if (!use.prior) return kIOReturnNotReady;
                if (auto status = use.prior->status.load(std::memory_order_acquire)) return status;
            }
        }
        return kIOReturnSuccess;
    }

    void complete(IOReturn status)
    {
        if (!update) return;
        update->status.store(status, std::memory_order_release);
        dispatch_group_leave(update->ready);
    }
};
}
