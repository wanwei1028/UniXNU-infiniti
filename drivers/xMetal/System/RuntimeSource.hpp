// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <cstring>

@protocol xMetalCompilerOutput
- (id)libraryDataContents;
@end

namespace xmetal::driver::source {
inline NSData *archive(id library)
{
    Class cls = objc_lookUpClass("_MTLLibrary");
    if (!cls || object_getClass(library) != cls) return nil;
    auto getter = class_getInstanceMethod(cls, @selector(libraryDataContents));
    auto types = getter ? method_getTypeEncoding(getter) : nullptr;
    if (!types || std::strcmp(types, "@16@0:8")) return nil;
    NSData *data = [(id<xMetalCompilerOutput>)library libraryDataContents];
    if (![data isKindOfClass:NSData.class] || data.length < 88 || std::memcmp(data.bytes, "MTLB", 4)) return nil;
    return [data copy];
}

inline id reload(id<MTLDevice> device, id<MTLLibrary> compiled, NSError *diagnostic, NSError **error)
{
    if (error) *error = diagnostic;
    if (!compiled && diagnostic) return nil;
    NSData *bytes = compiled.device == device ? archive(compiled) : nil;
    if (!bytes) {
        if (error) *error = [NSError errorWithDomain:MTLLibraryErrorDomain code:MTLLibraryErrorUnsupported
            userInfo:@{NSLocalizedDescriptionKey: @"Metal did not return a device library archive"}];
        return nil;
    }
    dispatch_data_t data = dispatch_data_create(bytes.bytes, bytes.length, nullptr, ^{ (void)bytes; });
    NSError *why = nil;
    id result = [device newLibraryWithData:data error:&why];
    if (error && (!result || why)) *error = why ?: [NSError errorWithDomain:MTLLibraryErrorDomain
                                                        code:MTLLibraryErrorInternal userInfo:nil];
    return result;
}
} // namespace xmetal::driver::source
