// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import "../xMetalLibrary.h"
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/message.h>
#import <objc/runtime.h>
#include <cstdint>
#include <cstring>
#include <initializer_list>

namespace xmetal::driver {
inline bool stitchClassIsA(id object, Class expected)
{
    for (Class cls = object_getClass(object); cls; cls = class_getSuperclass(cls)) {
        if (cls == expected) return true;
    }
    return false;
}

// Use the native AIR frontend only for materializing an already validated
// specialization. The returned bytes still pass through xMetal DAG linking.
inline NSData *specializedStitchAir(id device, Class base, dispatch_data_t archive,
                                    MTLFunctionDescriptor *descriptor, MTLFunctionType expected,
                                    NSError **error)
{
    auto unsupported = [&](NSString *detail) -> NSData * {
        if (error) {
            *error = [NSError errorWithDomain:MTLLibraryErrorDomain code:MTLLibraryErrorUnsupported
                                     userInfo:@{NSLocalizedDescriptionKey: detail}];
        }
        return nil;
    };
    if (error) *error = nil;
    static thread_local bool specializing = false;
    if (specializing) return unsupported(@"Reentrant native DAG specialization");
    if (!base || !stitchClassIsA(device, base)) return unsupported(@"Invalid native DAG device class");
    const SEL load=@selector(newLibraryWithData:error:);
    Method loadMethod=class_getInstanceMethod(base,load);
    const char *loadABI=loadMethod ? method_getTypeEncoding(loadMethod) : nullptr;
    if (!loadABI || std::strcmp(loadABI,"@32@0:8@16^@24"))
        return unsupported(@"Native Metal library loader ABI unavailable");

    specializing = true;
    struct ResetSpecializing {
        bool &active;
        ~ResetSpecializing() { active = false; }
    } reset{specializing};
    struct objc_super receiver{device,base};
    // The native method is from the new family, so the C dispatch returns
    // a retained object. Do not call xMetal's overridden library loader.
    auto send=reinterpret_cast<void *(*)(struct objc_super *,SEL,dispatch_data_t,NSError **)>(objc_msgSendSuper);
    id<MTLLibrary> library=CFBridgingRelease(send(&receiver,load,archive,error));
    if (!library) {
        if (error && *error) return nil;
        return unsupported(@"Native Metal library loader returned no library");
    }
    if (stitchClassIsA(library, xMetalLibrary.class) ||
        ![library respondsToSelector:@selector(newFunctionWithDescriptor:error:)])
        return unsupported(@"Native Metal library loader returned an unsupported library");
    id<MTLFunction> function=[library newFunctionWithDescriptor:descriptor error:error];
    if (!function) {
        if (error && *error) return nil;
        return unsupported(@"Native Metal specialization returned no function");
    }
    if (stitchClassIsA(function, xMetalFunction.class) ||
        function.functionType!=expected || ![function.name isEqualToString:descriptor.name])
        return unsupported(@"Native Metal specialization returned a different function");
    for (const char *getter:{"bitcodeData","bitcodeDataInternal"}) {
        SEL selector=sel_registerName(getter);
        Method method=class_getInstanceMethod(object_getClass(function),selector);
        const char *abi=method ? method_getTypeEncoding(method) : nullptr;
        if (!abi || std::strcmp(abi,"@16@0:8")) continue;
        auto get=reinterpret_cast<id (*)(id,SEL)>(objc_msgSend);
        id object=get(function,selector);
        if (![object isKindOfClass:NSData.class]) continue;
        NSData *data=object;
        if (data.length<20 || data.length>UINT32_MAX) continue;
        uint32_t header[4];
        std::memcpy(header,data.bytes,sizeof(header));
        if (header[0]!=UINT32_C(0x0b17c0de) || header[2]<20 || header[2]>data.length ||
            header[3]<4 || header[3]>data.length-header[2]) continue;
        uint32_t magic;
        std::memcpy(&magic,static_cast<const uint8_t *>(data.bytes)+header[2],sizeof(magic));
        if (magic==UINT32_C(0xdec04342)) return [data copy];
    }
    return unsupported(@"Native Metal specialization did not provide wrapped AIR");
}
} // namespace xmetal::driver
