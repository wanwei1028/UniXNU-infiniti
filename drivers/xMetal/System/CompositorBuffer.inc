// SPDX-License-Identifier: BSD-2-Clause-Patent
- (CFTimeInterval)kernelStartTime { return double(_kernel.startNs.load(std::memory_order_acquire))*1e-9; }
- (CFTimeInterval)kernelEndTime { return double(_kernel.endNs.load(std::memory_order_acquire))*1e-9; }
// Anchor completed GPU timestamps to the calibrated submission interval until
// the KMD exports per-command-buffer 19.2 MHz AON CP ticks directly.
- (CFTimeInterval)GPUStartTime
{
    if (self.status != MTLCommandBufferStatusCompleted) return 0;
    const uint64_t start = _kernel.startNs.load(std::memory_order_acquire);
    const uint64_t end = _kernel.endNs.load(std::memory_order_acquire);
    return (start && end >= start) ? double(start)*1e-9 : 0;
}
- (CFTimeInterval)GPUEndTime
{
    if (self.status != MTLCommandBufferStatusCompleted) return 0;
    const uint64_t start = _kernel.startNs.load(std::memory_order_acquire);
    const uint64_t end = _kernel.endNs.load(std::memory_order_acquire);
    return (start && end >= start) ? double(end)*1e-9 : 0;
}
- (void)recordEvent:(id<MTLEvent>)event value:(uint64_t)value signal:(BOOL)signal
{
    const bool valid = object_getClass(event) == xMetalQueueEvent.class ?
        (id)event.device == self.device : [event conformsToProtocol:@protocol(MTLSharedEvent)];
    @synchronized (self) {
        [self checkMutable];
        checkState(!_encoding, @"End encoding before synchronizing an event");
        if (!valid) {
            [self recordFirstEncodeError:kIOReturnBadArgument source:"event-args"];
            return;
        }
        try {
            if (!_events) _events = std::make_unique<EventPlan>();
            if (_retainResources) [_retained addObject:(id)event];
            _events->points.push_back({event,value,_operations.size(),_copies.size(),bool(signal)});
        } catch (const std::bad_alloc &) {
            [self recordFirstEncodeError:kIOReturnNoMemory source:"event-oom"];
        }
    }
}
- (void)requireEvent:(const std::shared_ptr<SharedEvents> &)wait
{
    // Called on a fresh, private Metal 4 submission before replaying work.
    try {
        if (!_events) _events = std::make_unique<EventPlan>();
        _events->points.push_back({nil,wait->target,0,0,false,wait});
    } catch (const std::bad_alloc &) {
        [self recordFirstEncodeError:kIOReturnNoMemory source:"require-event-oom"];
    }
}
- (void)encodeWaitForEvent:(id<MTLEvent>)event value:(uint64_t)value
{
    [self recordEvent:event value:value signal:NO];
}
- (void)encodeSignalEvent:(id<MTLEvent>)event value:(uint64_t)value
{
    [self recordEvent:event value:value signal:YES];
}
- (void)pushDebugGroup:(NSString *)name
{
    @synchronized (self) {
        [self checkMutable];
        if (!_debugGroups) _debugGroups = [NSMutableArray array];
        [_debugGroups addObject:[name copy]];
    }
}
- (void)popDebugGroup
{
    @synchronized (self) {
        [self checkMutable];
        checkState(_debugGroups.count, @"No active debug group");
        [_debugGroups removeLastObject];
    }
}
- (NSUInteger)protectionOptions { return 0; }
- (void)setProtectionOptions:(NSUInteger)options
{
    @synchronized (self) {
        [self checkMutable];
        if (options) [self recordFirstEncodeError:kIOReturnUnsupported source:"protection-options"];
    }
}
- (void)setResponsibleTaskIDs:(const uint32_t *)ids count:(uint32_t)count
{
    @synchronized (self) {
        [self checkMutable];
        if (count && (!ids || count > self.device.maxBufferLength / sizeof(*ids))) {
            [self recordFirstEncodeError:kIOReturnBadArgument source:"responsible-tasks"];
            return;
        }
        _responsibleTasks = count ? [NSData dataWithBytes:ids length:sizeof(*ids)*count] : nil;
    }
}
- (BOOL)commitAndWaitUntilSubmitted
{
    // The result describes the pending queue. Execution errors live on the command.
    return [self commitToQueue:dispatch_semaphore_create(0)];
}
