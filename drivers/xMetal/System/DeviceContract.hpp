// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <TargetConditionals.h>
#include <cstdlib>
#include <cstring>

namespace xmetal::driver::contract {
// Declarations are necessary but insufficient. Walk the actual protocol
// metadata of this OS, including inherited requirements, without sending
// messages to an uninitialized device or declaring any private protocol.
inline bool applicable(Protocol *protocol, SEL selector)
{
#if TARGET_OS_IOS && !TARGET_OS_MACCATALYST
    // These four names occur in 24A446 protocol metadata but are explicitly
    // API_UNAVAILABLE(ios) in the SDK. Never suppress a same-named SPI entry.
    if (protocol_isEqual(protocol, @protocol(MTLDevice))) {
        const char *name = sel_getName(selector);
        return std::strcmp(name, "isHeadless") && std::strcmp(name, "isLowPower") &&
               std::strcmp(name, "isRemovable") && std::strcmp(name, "isDepth24Stencil8PixelFormatSupported");
    }
#else
    (void)protocol;
    (void)selector;
#endif
    return true;
}

inline bool sameType(const char *a, const char *b)
{
    if (!a || !b) return false;
    // Protocol metadata can retain the static name of an object. A block
    // (@?) or pointer to an object (^@) is never equivalent to an object.
    auto object = [](const char *t) { return t[0] == '@' && (!t[1] || t[1] == '"'); };
    return (object(a) && object(b)) || !std::strcmp(a, b);
}

inline bool sameResult(const char *actual, const char *required)
{
    if (sameType(actual, required)) return true;
    // The SDK may encode a forward-declared C struct as an opaque handle
    // and the framework return it as void*. Both are one data pointer.
    // Do not extend this to arguments, object pointers or concrete structs.
    if (!actual || !required || std::strcmp(actual, "^v") || std::strncmp(required, "^{", 2))
        return false;
    const auto *end = std::strchr(required + 2, '=');
    if (!end || end == required + 2 || std::strcmp(end, "=}")) return false;
    return required + 2 + std::strspn(required + 2,
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_0123456789") == end;
}

inline bool matches(Method method, const char *required)
{
    if (!method || !required) return false;
    const char *actual = method_getTypeEncoding(method);
    if (!actual) return false;
    if (!std::strcmp(required, actual)) return true;
    auto *a = [NSMethodSignature signatureWithObjCTypes:actual];
    auto *b = [NSMethodSignature signatureWithObjCTypes:required];
    if (!a || !b || a.numberOfArguments != b.numberOfArguments ||
        !sameResult(a.methodReturnType, b.methodReturnType)) return false;
    for (NSUInteger i = 0; i < a.numberOfArguments; ++i)
        if (!sameType([a getArgumentTypeAtIndex:i], [b getArgumentTypeAtIndex:i])) return false;
    return true;
}

inline bool covers(Class device, Protocol *protocol, unsigned depth = 0)
{
    if (!device || !protocol || depth > 16) return false;
    unsigned ownInstance = 0;
    for (int instance = 1; instance >= 0; --instance) {
        unsigned count = 0;
        auto *methods = protocol_copyMethodDescriptionList(protocol, YES, instance, &count);
        bool ok = methods || !count;
        if (instance) ownInstance = count;
        for (unsigned i = 0; ok && i < count; ++i) {
            const auto &m = methods[i];
            if (!m.name) ok = false;
            else if (applicable(protocol, m.name)) {
                ok = matches(instance ? class_getInstanceMethod(device, m.name) :
                                        class_getClassMethod(device, m.name), m.types);
#if defined(XMETAL_DRIVER_BUNDLE)
                if (!ok) NSLog(@"xMetal incompatible %s.%s", protocol_getName(protocol), sel_getName(m.name));
#endif
            }
        }
        std::free(methods);
        if (!ok) return false;
    }
    unsigned count = 0;
    auto bases = protocol_copyProtocolList(protocol, &count);
    // Allow zero own required instance methods at depth 0 when base protocols carry coverage.
    bool ok = (bases || !count) && (depth || ownInstance || count);
    for (unsigned i = 0; ok && i < count; ++i) ok = covers(device, bases[i], depth + 1);
    std::free(bases);
    return ok;
}

inline bool complete(Class device, Protocol *protocol)
{
    Class owner = device;
    while (owner && protocol && !class_conformsToProtocol(owner, protocol)) owner = class_getSuperclass(owner);
    return owner && covers(device, protocol);
}
} // namespace xmetal::driver::contract
