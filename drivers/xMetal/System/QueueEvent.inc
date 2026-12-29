// SPDX-License-Identifier: BSD-2-Clause-Patent
@implementation xMetalQueueEvent {
    struct Wait {
        uint64_t value;
        std::weak_ptr<SharedEvents> state;
    };
    std::vector<Wait> _waits;
    uint64_t _value;
}
@synthesize device = _device, label = _label;
- (instancetype)initWithDevice:(id<MTLDevice>)device
{
    if ((self = [super init])) _device = device;
    return self;
}
- (IOReturn)waitFor:(uint64_t)value pending:(const std::weak_ptr<SharedEvents> &)pending
{
    @synchronized (self) {
        if (_value >= value) return kIOReturnSuccess;
        _waits.erase(std::remove_if(_waits.begin(), _waits.end(),
                                    [](const Wait &w) { return w.state.expired(); }), _waits.end());
        try { _waits.push_back({value, pending}); }
        catch (const std::bad_alloc &) { return kIOReturnNoMemory; }
        return kIOReturnNotReady;
    }
}
- (void)advanceTo:(uint64_t)value
{
    @synchronized (self) {
        if (value <= _value) return;
        _value = value;
        auto end = std::remove_if(_waits.begin(), _waits.end(), [value](const Wait &w) {
            if (w.value > value) return w.state.expired();
            auto weak = w.state;
            dispatch_async(SharedEvents::queue(), ^{
                if (auto state = weak.lock()) state->finish(kIOReturnSuccess);
            });
            return true;
        });
        _waits.erase(end, _waits.end());
    }
}
@end

@implementation xMetalSharedEvent {
    id<MTLSharedEvent> _backing;
}
- (instancetype)initWithDevice:(id<MTLDevice>)device backing:(id<MTLSharedEvent>)backing
{
    if (!device || !backing || !(self = [super init])) return nil;
    _backing = backing;
    return self;
}
- (id<MTLDevice>)device { return _backing.device; }
- (NSString *)label { return _backing.label; }
- (void)setLabel:(NSString *)label { _backing.label = label; }
- (uint64_t)signaledValue { return _backing.signaledValue; }
- (void)setSignaledValue:(uint64_t)value { _backing.signaledValue = value; }
- (MTLSharedEventHandle *)newSharedEventHandle { return [_backing newSharedEventHandle]; }
- (void)notifyListener:(MTLSharedEventListener *)listener atValue:(uint64_t)value
                 block:(MTLSharedEventNotificationBlock)block
{
    if (!block) [NSException raise:NSInvalidArgumentException format:@"Missing shared event notification block"];
    MTLSharedEventNotificationBlock copy = [block copy];
    [_backing notifyListener:listener atValue:value block:^(id<MTLSharedEvent>, uint64_t signaled) {
        copy(self, signaled);
    }];
}
- (BOOL)waitUntilSignaledValue:(uint64_t)value timeoutMS:(uint64_t)milliseconds
{
    return [_backing waitUntilSignaledValue:value timeoutMS:milliseconds];
}
@end
