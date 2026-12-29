// SPDX-License-Identifier: BSD-2-Clause-Patent
// Ordinary NSBundle client. Linked separately with no xMetal symbols.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <initializer_list>

@protocol DriverFactory
- (instancetype)initWithAcceleratorPort:(mach_port_t)port;
@end

static NSArray<NSString *> *abi(const char *types)
{
    if (!types) return nil;
    NSMethodSignature *s = [NSMethodSignature signatureWithObjCTypes:types];
    if (!s) return nil;
    NSMutableArray *signature = [NSMutableArray array];
    for (NSUInteger n = 0; n <= s.numberOfArguments; ++n) {
        const char *t = n ? [s getArgumentTypeAtIndex:n - 1] : s.methodReturnType;
        // Protocol encodings may include the static type of an object.
        if (*t == '@' && t[1] == '"') t = "@";
        [signature addObject:[NSString stringWithUTF8String:t]];
    }
    return signature;
}

static NSDictionary *inspect(Class driver, Protocol *p)
{
    if (!p) return @{@"present": @NO};
    NSMutableArray *missing = [NSMutableArray array];
    NSMutableArray *mismatch = [NSMutableArray array];
    unsigned count = 0;
    for (BOOL instance : {YES, NO}) {
        unsigned n = 0;
        auto methods = protocol_copyMethodDescriptionList(p, YES, instance, &n);
        count += n;
        for (unsigned i = 0; i < n; ++i) {
            auto item = methods[i];
            Method m = instance ? class_getInstanceMethod(driver, item.name) :
                                  class_getClassMethod(driver, item.name);
            if (!m) {
                [missing addObject:NSStringFromSelector(item.name)];
            } else if (![abi(item.types) isEqualToArray:abi(method_getTypeEncoding(m))]) {
                [mismatch addObject:NSStringFromSelector(item.name)];
            }
        }
        free(methods);
    }
    return @{@"present": @YES, @"adopted": @(!!class_conformsToProtocol(driver, p)),
             @"required": @(count), @"missing": missing, @"differentEncoding": mismatch};
}

int main(int argc, const char **argv)
{
    @autoreleasepool {
        if (argc != 2 || objc_lookUpClass("xMetalDevice")) return 2;
        NSBundle *bundle = [NSBundle bundleWithPath:[NSString stringWithUTF8String:argv[1]]];
        NSError *error = nil;
        if (!bundle || ![bundle loadAndReturnError:&error]) {
            NSLog(@"bundle load failed %@", error);
            return 3;
        }
        Class cls = [bundle classNamed:@"xMetalDevice"];
        Class base = objc_lookUpClass("_MTLDevice");
        if (!cls || !base || cls != bundle.principalClass ||
            ![cls isSubclassOfClass:base] || class_getSuperclass(cls) != base ||
            [NSBundle bundleForClass:cls] != bundle || !class_getImageName(cls) ||
            ![bundle.executablePath isEqualToString:[NSString stringWithUTF8String:class_getImageName(cls)]])
            return 4;
        Method method = class_getInstanceMethod(cls, @selector(initWithAcceleratorPort:));
        if (!method || ![abi(method_getTypeEncoding(method)) isEqualToArray:@[@"@", @"@", @":", @"I"]])
            return 5;
        for (mach_port_t invalid : {mach_port_t(MACH_PORT_NULL), MACH_PORT_DEAD}) {
            id<DriverFactory> allocated = [cls alloc];
            if (!allocated || [allocated initWithAcceleratorPort:invalid]) return 6;
        }
        NSDictionary *report = @{@"target": @"macOS", @"image": bundle.executablePath.lastPathComponent,
            @"deviceClass": NSStringFromClass(cls), @"superclass": NSStringFromClass(base),
            @"rejectedInvalidPorts": @2, @"systemSelection": @NO,
            @"MTLDevice": inspect(cls, @protocol(MTLDevice)),
            @"MTLDeviceSPI": inspect(cls, objc_getProtocol("MTLDeviceSPI"))};
        NSData *json = [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingSortedKeys error:&error];
        if (!json || fwrite(json.bytes, 1, json.length, stdout) != json.length) return 7;
        puts("");
    }
    return 0;
}
