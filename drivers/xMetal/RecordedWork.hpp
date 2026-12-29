// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import "xMetal.h"
#include "NativeSession.hpp"
#include <type_traits>

@interface xMetalTexture (RenderLevel)
- (xMetalTexture *)renderViewAtLevel:(NSUInteger)level;
- (NSUInteger)implicitRenderLevel;
@end

// Record Metal resources weakly, retaining no publicly observable wrapper
// during a deferred submission. Only the worker may instantiate a snapshot.
// A missing record, storage change or unsupported work cancels the batch.
namespace xmetal::driver {
class BorrowedResources {
public:
    using Programs = std::vector<std::shared_ptr<const ProgramSet>>;
    struct Pins {
        std::vector<std::shared_ptr<Buffer>> buffers;
        Programs programs;
    };
private:
    struct Entry {
        __weak NSObject *object;
        const Buffer *identity;
        BOOL (*pin)(xMetalDevice *, NSObject *, Programs &);
        NSUInteger level = 0;
    };
    std::vector<Entry> objects_;
    std::vector<xMetalBuffer *> uploads_;
    std::vector<id> retained_;
public:
    void keepUpload(xMetalBuffer *buffer) { uploads_.push_back(buffer); }
    void keepResource(id object) { if (object) retained_.push_back(object); }
    template<class T> struct Handle {
        NSUInteger index = NSNotFound;
        T *operator()(NSArray *resolved) const { return index == NSNotFound ? nil : resolved[index]; }
    };
    template<class T> Handle<T> bind(T *object) {
        if (!object) return {};
        NSUInteger level = 0;
        if constexpr (std::is_same_v<T, xMetalTexture>) {
            level = object.implicitRenderLevel;
            if (level) object = object.parentTexture;
        }
        objects_.push_back({object, [object backing], nullptr, level});
        return {objects_.size() - 1};
    }
    // The encoder validated the concrete class and device. A weak load
    // can only return that exact pipeline or nil. Keep its resident code,
    // never the public object, until the native session retires the batch.
    template<class T> Handle<T> pipeline(T *object) {
        if (!object) return {};
        objects_.push_back({object, nullptr, [](xMetalDevice *device, NSObject *value,
                                               Programs &programs) -> BOOL {
            T *state = static_cast<T *>(value);
            return state && state.device == device && [state pinPrograms:programs];
        }});
        return {objects_.size() - 1};
    }
    // Samplers have immutable state and no BO. Keep only a weak handle
    // until the worker can resolve the complete set of dependencies.
    template<class T> Handle<T> descriptor(T *object) {
        if (!object) return {};
        objects_.push_back({object, nullptr, [](xMetalDevice *device, NSObject *value, Programs &) -> BOOL {
            T *state = static_cast<T *>(value);
            return state && state.device == device;
        }});
        return {objects_.size() - 1};
    }
    [[nodiscard]] IOReturn acquire(xMetalDevice *, NSMutableArray *,
                                   Pins &) const;
    void clear() { objects_.clear(); uploads_.clear(); retained_.clear(); }
};

#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
// Retained transformed draws have one owner and one worker. Blocks never
// move live entries. Unretained and indirect commands keep their resolver.
struct TransformCapture;
struct RecordedTransform;
class TransformStore final {
    std::vector<std::vector<RecordedTransform>> blocks_;
public:
    TransformStore();
    ~TransformStore();
    RecordedTransform *capture(const TransformCapture &);
    void clear();
    static bool maySplitBatch(const RecordedTransform &);
    static IOReturn append(RecordedTransform &, Session::Batch &);
};
#endif
}
@protocol xMetalRecordedWork;
typedef id<xMetalRecordedWork> (^xMetalResolveWork)(NSArray *resolved);

// Only immutable, device-owned work may reach the worker queue. Encoders never
// submit or issue callbacks directly. Session owns the driver and its fences.
@protocol xMetalRecordedWork <NSObject>
- (IOReturn)appendToBatch:(xmetal::driver::Session::Batch &)batch;
@optional
// An unadapted work item cannot enter an unretained command. Capture only
// value parameters and handles returned by the resource registry.
// Never capture self, the original arrays, a resource, or a borrowed pointer.
- (xMetalResolveWork)borrowResources:(xmetal::driver::BorrowedResources &)bindings;
- (BOOL)maySplitBatch;
@end

@interface xMetalCommandBuffer (Recording)
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
- (void)recordTransform:(const xmetal::driver::TransformCapture &)capture;
#endif
- (void)recordEncoderLabel:(NSString *)label;
- (void)recordSignpost:(NSString *)signpost;
- (void)beginNativeEncoding;
- (void)trackEncoderResource:(id)resource;
- (void)recordQueueBarrier;
- (void)requireSegmentGate;
- (void)recordTimestamp:(id)samples index:(NSUInteger)index barrier:(BOOL)barrier;
- (void)recordEncoderError:(IOReturn)error;
- (void)recordEncodeError:(IOReturn)error source:(const char *)source;
- (void)keepInternalResource:(id)resource;
- (void)trackRenderAttachment:(xMetalTexture *)texture;
- (void)recordFence:(xMetalFence *)fence update:(BOOL)update;
- (void)recordWork:(id<xMetalRecordedWork>)work error:(IOReturn)error;
- (void)endNativeEncoding;
@end

@interface xMetalTexture (NativeStorage)
- (xmetal::driver::Buffer *)backing;
- (BOOL)displayShaderRead;
- (NSUInteger)bytesPerRow;
- (xMetalTexture *)mipRoot;
- (NSUInteger)mipBase;
- (BOOL)mip:(NSUInteger)level offset:(NSUInteger *)offset pitch:(NSUInteger *)pitch;
@end

#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_FDL)
@interface xMetalDevice (RenderSpill)
- (xMetalTexture *)newSpillTextureWithDescriptor:(MTLTextureDescriptor *)descriptor;
@end
#endif

@interface xMetalBuffer (NativeStorage)
- (xmetal::driver::Buffer *)backing;
@end
