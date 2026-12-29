// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <type_traits>

namespace xmetal::driver {

// The SDK exposes indexed attachments, without a count. Check the first
// slot explicitly and require whole-descriptor equality with a fresh SDK
// descriptor for all other slots. Reject an unknown class or copy before
// reading its state. The immutable snapshot never reaches the worker.
template<class Pass>
static bool defaultPass(Pass *requested, Pass *defaults)
{
    Class type = object_getClass(defaults);
    if (!type || object_getClass(requested) != type) return false;
    Pass *snapshot = [requested copy];
    if (object_getClass(snapshot) != type || snapshot == requested) return false;
    if constexpr (std::is_same_v<Pass, MTLComputePassDescriptor>) {
        if (snapshot.dispatchType != MTLDispatchTypeSerial) return false;
    }
    auto sample = snapshot.sampleBufferAttachments[0];
    if (!sample || sample.sampleBuffer || sample.startOfEncoderSampleIndex != MTLCounterDontSample ||
        sample.endOfEncoderSampleIndex != MTLCounterDontSample) return false;
    return [defaults isEqual:snapshot];
}

} // namespace xmetal::driver
