// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <IOKit/IOReturn.h>
#include <algorithm>
#include <atomic>
#include <cstring>
#include <mach-o/dyld.h>
#include <memory>
#include <stdlib.h>
#include <vector>

namespace xmetal::driver { struct SharedEvents; }

@protocol xMetalSharedEventInit
- (instancetype)initWithOptions:(NSInteger)options;
- (instancetype)initWithSharedEventHandle:(MTLSharedEventHandle *)handle;
@end

@interface xMetalQueueEvent : NSObject <MTLEvent>
- (instancetype)initWithDevice:(id<MTLDevice>)device;
- (IOReturn)waitFor:(uint64_t)value pending:(const std::weak_ptr<xmetal::driver::SharedEvents> &)pending;
- (void)advanceTo:(uint64_t)value;
@end

@interface xMetalSharedEvent : NSObject <MTLSharedEvent>
- (instancetype)initWithDevice:(id<MTLDevice>)device backing:(id<MTLSharedEvent>)backing;
@end

@interface xMetalSharedEvent (QueueWait)
- (id<MTLSharedEvent>)eventForQueueWait;
@end

// Only the event owns this list. A failed producer can wake existing waiters
// without incrementing the timeline or poisoning a later use of the event.
@interface xMetalEventWaiters : NSObject {
@public
    std::vector<std::weak_ptr<xmetal::driver::SharedEvents>> pending;
}
@end

namespace xmetal::driver {
// Each notification owns a distinct, one-shot result. Metal 4 can attach the
// same result to several submissions. Listeners never own a command buffer.
struct SharedEvents : std::enable_shared_from_this<SharedEvents> {
    dispatch_group_t ready = dispatch_group_create();
    std::atomic<IOReturn> status{kIOReturnNotReady};
    const uint64_t target;
    bool finished = false;
    id<MTLEvent> owner = nil;

    explicit SharedEvents(uint64_t value) : target(value) { dispatch_group_enter(ready); }
    ~SharedEvents() { if (!finished) dispatch_group_leave(ready); }

    static dispatch_queue_t queue()
    {
        static dispatch_queue_t q = [] {
            bool compositor = false;
            char path[512]{};
            uint32_t size = sizeof(path);
            if (!_NSGetExecutablePath(path, &size)) {
                const char *base = std::strrchr(path, '/');
                const char *name = base ? base + 1 : path;
                compositor = !std::strcmp(name, "backboardd") || !std::strcmp(name, "WindowServer");
            }
            if (!compositor) {
                const char *prog = getprogname();
                compositor = prog && (!std::strcmp(prog, "backboardd") || !std::strcmp(prog, "WindowServer"));
            }
            dispatch_queue_attr_t attr = compositor
                ? dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0)
                : DISPATCH_QUEUE_SERIAL;
            return dispatch_queue_create("org.unixnu.xMetal.events", attr);
        }();
        return q;
    }

    // Registration, notification, failure and destruction share this serial
    // queue. A late notification cannot release another point in the stream.
    void finish(IOReturn error)
    {
        if (finished) return;
        finished = true;
        status.store(error, std::memory_order_release);
        owner = nil;
        dispatch_group_leave(ready);
    }

    static xMetalEventWaiters *waiters(id<MTLEvent> event, bool create)
    {
        static char key;
        xMetalEventWaiters *list = objc_getAssociatedObject(event, &key);
        if (!list && create) {
            list = [xMetalEventWaiters new];
            objc_setAssociatedObject(event, &key, list, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return list;
    }

    void listen(id<MTLEvent> event)
    {
        if (!event) return finish(kIOReturnBadArgument);
        auto weak = weak_from_this();
        @try {
            if (object_getClass(event) == xMetalQueueEvent.class) {
                auto result = [(xMetalQueueEvent *)event waitFor:target pending:weak];
                if (result != kIOReturnNotReady) return finish(result);
            } else {
                auto shared = object_getClass(event) == xMetalSharedEvent.class ?
                    [(xMetalSharedEvent *)event eventForQueueWait] : (id<MTLSharedEvent>)event;
                if (shared.signaledValue >= target) return finish(kIOReturnSuccess);
                static auto listener = [[MTLSharedEventListener alloc] initWithDispatchQueue:queue()];
                if (!listener) return finish(kIOReturnNoMemory);
                [shared notifyListener:listener atValue:target block:^(id<MTLSharedEvent>, uint64_t value) {
                    if (auto state = weak.lock())
                        state->finish(value >= state->target ? kIOReturnSuccess : kIOReturnIOError);
                }];
            }
            auto list = waiters(event, true);
            if (!list) return finish(kIOReturnNoMemory);
            auto &pending = list->pending;
            pending.erase(std::remove_if(pending.begin(), pending.end(), [](const auto &w) {
                auto state = w.lock();
                return !state || state->finished;
            }), pending.end());
            try { pending.push_back(weak); }
            catch (const std::bad_alloc &) { finish(kIOReturnNoMemory); }
        } @catch (NSException *) { finish(kIOReturnIOError); }
    }

    static std::shared_ptr<SharedEvents> arm(id<MTLEvent> event, uint64_t value, bool retain)
    {
        auto state = std::make_shared<SharedEvents>(value);
        if (retain) state->owner = event;
        __weak id<MTLEvent> source = event;
        dispatch_async(queue(), ^{ @autoreleasepool { state->listen(source); } });
        return state;
    }

    static void fail(id<MTLEvent> event, uint64_t value, IOReturn error)
    {
        if (!event) return;
        dispatch_async(queue(), ^{ @autoreleasepool {
            auto list = waiters(event, false);
            if (!list) return;
            uint64_t reached = 0;
            if (object_getClass(event) != xMetalQueueEvent.class) {
                @try { reached = [(id<MTLSharedEvent>)event signaledValue]; }
                @catch (NSException *) {}
            }
            for (auto &weak : list->pending) {
                if (auto state = weak.lock(); state && state->target <= value)
                    state->finish(state->target <= reached ? kIOReturnSuccess : error);
            }
        }});
    }
};

struct EventPlan {
    struct Point {
        __weak id<MTLEvent> event;
        uint64_t value;
        size_t operations, copies;
        bool signal;
        std::shared_ptr<SharedEvents> wait{};
    };
    std::vector<Point> points;
    size_t next = 0, operations = 0, copies = 0, cut = 0;

    const Point *boundary() const { return next < points.size() ? &points[next] : nullptr; }

    static IOReturn signal(const Point &p)
    {
        auto event = p.event;
        if (!event) return kIOReturnBadArgument;
        @try {
            if (object_getClass(event) == xMetalQueueEvent.class) {
                [(xMetalQueueEvent *)event advanceTo:p.value];
            } else @synchronized (event) {
                auto shared = (id<MTLSharedEvent>)event;
                if (shared.signaledValue < p.value) shared.signaledValue = p.value;
            }
        } @catch (NSException *) { return kIOReturnIOError; }
        return kIOReturnSuccess;
    }

    void fail(IOReturn error) const
    {
        for (size_t i = next; i < points.size(); ++i) {
            const auto &p = points[i];
            if (p.signal) SharedEvents::fail(p.event, p.value, error);
        }
    }
};
} // namespace xmetal::driver
