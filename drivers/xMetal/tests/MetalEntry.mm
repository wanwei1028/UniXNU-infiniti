// SPDX-License-Identifier: BSD-2-Clause-Patent
// The default build observes identity only. Extra probes always use the
// selected device, with a detached CAMetalLayer only on explicit request.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/runtime.h>
#include <IOKit/IOKitLib.h>
#include <TargetConditionals.h>
#include <cstdio>
#include <CoreFoundation/CFByteOrder.h>
#if defined(XMETAL_SYSTEM_PROBE)
#include "SystemProbe.hpp"
#include "wave1/BootSession.hpp"
namespace systemprobe {
NSDictionary *rgbaCases(id<MTLDevice>);
}
NSDictionary *checkSystemTiles(id<MTLDevice>, NSString *);
#include <sys/stat.h>
#include <fcntl.h>
#include <cerrno>
#include <unistd.h>
#include <signal.h>
#include <cstring>
#endif
#if defined(XMETAL_VERIFY_DEVICE_WORK)
#include "DeviceWork.hpp"
#endif

namespace {
enum Verdict : int {
    FactoryIdentityObserved = 0, // Current process and boot, identity only.
    NoDefaultDevice = 2,
    InconsistentList = 3,
    RegistryUnavailable = 4,
    DifferentProvider = 5,
    ProtocolUnavailable = 6,
    ChannelDisagrees = 7,
    OtherDeviceClass = 8,
    DirectProviderOnly = 9,
    IncompleteIdentity = 10,
    BundleMismatch = 11,
    OtherPlatform = 12,
    ProviderMatches = 13, // Intermediate topology result only.
    PublicWorkFailed = 14,
    DeviceChanged = 15
};

struct Observation {
    bool device, conforms;
    size_t count, sameId;
    uint64_t deviceId, providerId;
    bool providerClass;
    uint64_t channelId = 0;
    uint64_t parentId = 0;
    bool accelerator = false;
    bool parentClass = false;
    bool listUnavailable = false;
    bool parentUnavailable = false;
    uint64_t childId = 0;
    bool edgeUnavailable = false;
};

struct Identity {
    bool nameMatches = false;
    bool classAgrees = false;
    bool hasImage = false;
    bool declaredMTLDevice = false;
    size_t sameRuntimeClass = 0;
    size_t sameObject = 0;
    bool bundleOwnsImage = false;
    bool separateImage = false;
    bool declaredSPI = false;
    bool pluginProperties = false;
    bool providerProperties = false;
    bool principalClass = false;
};

constexpr Verdict classify(Observation o, bool ios)
{
    if (o.listUnavailable) return InconsistentList;
    if (!o.device) return o.count ? InconsistentList : NoDefaultDevice;
    if (!o.conforms) return ProtocolUnavailable;
    if (!o.deviceId) return RegistryUnavailable;
    if ((ios && o.count != 1) || !o.count || o.sameId != 1) return InconsistentList;
    if (!o.providerId) return RegistryUnavailable;
    if (o.providerId != o.deviceId) return DifferentProvider;
    if (!o.providerClass) {
        if (!o.accelerator) return DifferentProvider;
        if (o.parentUnavailable || (o.parentClass && !o.parentId)) return RegistryUnavailable;
        if (!o.parentClass || o.parentId == o.deviceId) return DifferentProvider;
    } else if (o.parentId || o.parentClass || o.accelerator) return DifferentProvider;
    if (!o.channelId) return RegistryUnavailable;
    return o.channelId == (o.providerClass ? o.deviceId : o.parentId) ? ProviderMatches : ChannelDisagrees;
}
static_assert(classify({}, true) == NoDefaultDevice);
static_assert(classify({false,false,1,0,0,0,false}, true) == InconsistentList);
static_assert(classify({true,false,1,1,7,7,true}, true) == ProtocolUnavailable);
static_assert(classify({true,true,1,1,0,0,true}, true) == RegistryUnavailable);
static_assert(classify({true,true,2,1,7,7,true}, true) == InconsistentList);
static_assert(classify({true,true,2,1,7,7,true,7}, false) == ProviderMatches);
static_assert(classify({true,true,2,2,7,7,true}, false) == InconsistentList);
static_assert(classify({true,true,1,0,7,7,true}, true) == InconsistentList);
static_assert(classify({true,true,1,1,7,0,true}, true) == RegistryUnavailable);
static_assert(classify({true,true,1,1,7,7,false}, true) == DifferentProvider);
static_assert(classify({true,true,1,1,7,8,true}, true) == DifferentProvider);
static_assert(classify({true,true,1,1,7,7,true}, true) == RegistryUnavailable);
static_assert(classify({true,true,1,1,7,7,true,8}, true) == ChannelDisagrees);
static_assert(classify({true,true,1,1,7,7,true,7}, true) == ProviderMatches);

static_assert(classify({true,true,1,1,7,7,false,9,9,true,true}, true) == ProviderMatches);
static_assert(classify({true,true,1,1,7,7,false,9,8,true,true}, true) == ChannelDisagrees);
static_assert(classify({true,true,1,1,7,7,false,9,9,false,true}, true) == DifferentProvider);
static_assert(classify({true,true,1,1,7,7,false,9,9,true,false}, true) == DifferentProvider);
static_assert(classify({true,true,1,1,7,7,false,7,7,true,true}, true) == DifferentProvider);
static_assert(classify({true,true,1,1,7,7,true,7,9,true,true}, true) == DifferentProvider);

static_assert(classify({true,true,1,1,7,7,false,0,0,true,false,false,true}, true) == RegistryUnavailable);
static_assert(classify({true,true,1,1,7,7,false,0,0,true,true}, true) == RegistryUnavailable);
static_assert(classify({false,false,0,0,0,0,false,0,0,false,false,true}, true) == InconsistentList);

// An independently matched transport must lead directly back to the exact
// selected child. For a direct transport observation there is no selected
// child ID, so require one unambiguous accelerator before reporting the pair.
constexpr Verdict topology(const Observation &o, bool ios)
{
    const auto route = classify(o, ios);
    if (route != ProviderMatches) return route;
    if (o.edgeUnavailable) return RegistryUnavailable;
    if (!o.childId || o.childId == o.channelId || (!o.providerClass && o.childId != o.deviceId))
        return DifferentProvider;
    return ProviderMatches;
}

constexpr Verdict selection(const Observation &o, const Identity &i, bool ios)
{
    const auto route = topology(o, ios);
    if (route != ProviderMatches) return route;
    if (!i.nameMatches) return OtherDeviceClass;
    if (!i.classAgrees || !i.hasImage) return IncompleteIdentity;
    if (!i.declaredMTLDevice || !i.declaredSPI) return ProtocolUnavailable;
    if (i.sameRuntimeClass != 1) return InconsistentList;
    if (o.providerClass) return DirectProviderOnly;
    if (!i.pluginProperties || !i.providerProperties) return DifferentProvider;
    if (!i.bundleOwnsImage || !i.separateImage || !i.principalClass) return BundleMismatch;
    if (!ios) return OtherPlatform;
    return FactoryIdentityObserved;
}

constexpr Observation direct{true,true,1,1,9,9,true,9,0,false,false,false,false,7};
constexpr Observation child{true,true,1,1,7,7,false,9,9,true,true,false,false,7};
constexpr Identity candidate{true,true,true,true,1,1,true,true,true,true,true,true};
static_assert(selection(direct, candidate, true) == DirectProviderOnly);
static_assert(selection(child, candidate, true) == FactoryIdentityObserved);
static_assert(selection(child, candidate, false) == OtherPlatform);
static_assert(selection(child, {}, true) == OtherDeviceClass);
static_assert(selection(child, {true,false,true,true,1,1,true,true}, true) == IncompleteIdentity);
static_assert(selection(child, {true,true,false,true,1,1,true,true}, true) == IncompleteIdentity);
static_assert(selection(child, {true,true,true,false,1,1,true,true}, true) == ProtocolUnavailable);
static_assert(selection(child, {true,true,true,true,0,0,true,true,true,true,true,true}, true) == InconsistentList);
static_assert(selection(child, {true,true,true,true,1,1,false,true,true,true,true,true}, true) == BundleMismatch);
static_assert(selection(child, {true,true,true,true,1,1,true,false,true,true,true,true}, true) == BundleMismatch);
static_assert(topology({true,true,1,1,9,9,true,9}, true) == DifferentProvider);
static_assert(topology({true,true,1,1,7,7,false,9,9,true,true,false,false,8}, true) == DifferentProvider);
static_assert(topology({true,true,1,1,7,7,false,9,9,true,true,false,false,7,true}, true) == RegistryUnavailable);
// A wrapper may return another instance for the same GPU.
static_assert(selection(child, {true,true,true,true,1,0,true,true,true,true,true,true}, true) == FactoryIdentityObserved);

static_assert(selection(child, {true,true,true,true,1,1,true,true,false,true,true,true}, true) == ProtocolUnavailable);
static_assert(selection(child, {true,true,true,true,1,1,true,true,true,false,true,true}, true) == DifferentProvider);
static_assert(selection(child, {true,true,true,true,1,1,true,true,true,true,false,true}, true) == DifferentProvider);
static_assert(selection(child, {true,true,true,true,1,1,true,true,true,true,true,false}, true) == BundleMismatch);

// Independently read properties on the exact registry edge selected by
// Metal. Do not import, link or open the driver to manufacture evidence.
bool property(io_service_t service, CFStringRef key, CFTypeRef expected)
{
    auto actual = IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0);
    if (!actual) return false;
    bool equal = CFGetTypeID(actual) == CFGetTypeID(expected) && CFEqual(actual, expected);
    CFRelease(actual);
    return equal;
}

bool word(io_service_t service, CFStringRef key, uint32_t value)
{
    const auto encoded = CFSwapInt32HostToLittle(value);
    auto data = CFDataCreate(kCFAllocatorDefault, reinterpret_cast<const UInt8 *>(&encoded), sizeof(encoded));
    if (!data) return false;
    bool equal = property(service, key, data);
    CFRelease(data);
    return equal;
}

void verifyChildren(io_service_t transport, Observation &o)
{
    io_iterator_t children = IO_OBJECT_NULL;
    if (IORegistryEntryGetChildIterator(transport, kIOServicePlane, &children) != KERN_SUCCESS || !children) {
        o.edgeUnavailable = true;
        return;
    }
    size_t matches = 0;
    uint64_t verified = 0;
    while (const auto entry = IOIteratorNext(children)) {
        if (IOObjectConformsTo(entry, "IOAcceleratorES")) {
            uint64_t id = 0;
            if (IORegistryEntryGetRegistryEntryID(entry, &id) != KERN_SUCCESS || !id) {
                o.edgeUnavailable = true;
            } else if (o.providerClass || id == o.deviceId) {
                io_registry_entry_t parent = IO_OBJECT_NULL;
                if (IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS && parent) {
                    if (IOObjectIsEqualTo(parent, transport)) {
                        verified = id;
                        ++matches;
                    } else o.edgeUnavailable = true;
                    IOObjectRelease(parent);
                } else o.edgeUnavailable = true;
            }
        }
        IOObjectRelease(entry);
    }
    if (!IOIteratorIsValid(children)) o.edgeUnavailable = true;
    IOObjectRelease(children);
    if (!o.edgeUnavailable && matches == 1) o.childId = verified;
}

bool declares(Class type, Protocol *protocol)
{
    // Both declarations can be inherited from a device-family superclass.
    if (!protocol) return false;
    for (Class current = type; current; current = class_getSuperclass(current))
        if (class_conformsToProtocol(current, protocol)) return true;
    return false;
}

Observation observe(id<MTLDevice> device, Identity &i, NSString **className,
                    NSString **bundleName, NSString **imageName)
{
    Observation o{};
    NSArray<id<MTLDevice>> *devices = MTLCopyAllDevices();
    o.device = device != nil;
    o.listUnavailable = devices == nil;
    o.count = devices.count;
    if (!o.device) return o;
    Class actual = object_getClass(device);
    if (!actual) return o;
    *className = NSStringFromClass(actual);
    NSBundle *bundle = [NSBundle bundleForClass:actual];
    *bundleName = bundle.executablePath.lastPathComponent;
    const char *image = class_getImageName(actual);
    NSString *path = image ? [NSString stringWithUTF8String:image] : nil;
    *imageName = path.lastPathComponent;
    // Compare full paths from the already loaded class. A basename alone
    // cannot distinguish a system bundle from code linked into this probe.
    i.bundleOwnsImage = [bundle.bundlePath isEqualToString:@"/System/Library/Extensions/xMetal.bundle"] &&
                       [path isEqualToString:@"/System/Library/Extensions/xMetal.bundle/xMetal"] &&
                       [bundle.executablePath isEqualToString:path];
    NSString *probe = NSBundle.mainBundle.executablePath;
    i.separateImage = probe.length && path.length && ![path isEqualToString:probe];
    i.nameMatches = [*className isEqualToString:@"xMetalDevice"];
    i.classAgrees = actual == [device class];
    i.hasImage = [*imageName length] != 0;
    i.declaredMTLDevice = declares(actual, @protocol(MTLDevice));
    Protocol *spi = objc_getProtocol("MTLDeviceSPI");
    i.declaredSPI = declares(actual, spi);
    // Never load a class from a filesystem path. Check only the bundle that
    // already owns the selected class and the corresponding manifest.
    i.principalClass = i.bundleOwnsImage && bundle.isLoaded &&
        [bundle.bundleIdentifier isEqualToString:@"org.unixnu.xMetal"] &&
        [[bundle objectForInfoDictionaryKey:@"NSPrincipalClass"] isEqual:@"xMetalDevice"] &&
        bundle.principalClass == actual;
    o.conforms = [device conformsToProtocol:@protocol(MTLDevice)] &&
                 [device respondsToSelector:@selector(registryID)];
    if (!o.conforms) return o;
    o.deviceId = device.registryID;
    if (!o.deviceId) return o;
    for (id<MTLDevice> listed in devices) {
        if (![listed conformsToProtocol:@protocol(MTLDevice)] ||
            ![listed respondsToSelector:@selector(registryID)]) {
            o.conforms = false;
            return o;
        }
        if (listed.registryID == o.deviceId) {
            ++o.sameId;
            if (object_getClass(listed) == actual) ++i.sameRuntimeClass;
            if (listed == device) ++i.sameObject;
        }
    }
    // Follow the system-selected registry ID. An independently matched
    // NativeAdrenoGpuPublished service would not prove this relationship.
    auto match = IORegistryEntryIDMatching(o.deviceId);
    if (!match) return o;
    const auto provider = IOServiceGetMatchingService(kIOMainPortDefault, match);
    if (!provider) return o;
    uint64_t verified = 0;
    if (IORegistryEntryGetRegistryEntryID(provider, &verified) == KERN_SUCCESS && verified) {
        o.providerId = verified;
        o.providerClass = IOObjectConformsTo(provider, "NativeAdrenoGpuPublished");
    }
    // The board attaches its IOAcceleratorES service to the GPU transport.
    // Resolve only that direct IOService-plane edge. No ancestor search.
    if (!o.providerClass && o.providerId == o.deviceId && IOObjectConformsTo(provider, "IOAcceleratorES")) {
        o.accelerator = true;
        i.pluginProperties = property(provider, CFSTR("MetalPluginName"), CFSTR("xMetal")) &&
                             property(provider, CFSTR("MetalPluginClassName"), CFSTR("xMetalDevice"));
        io_registry_entry_t parent = IO_OBJECT_NULL;
        if (IORegistryEntryGetParentEntry(provider, kIOServicePlane, &parent) == KERN_SUCCESS && parent) {
            uint64_t parentId = 0;
            o.parentClass = IOObjectConformsTo(parent, "NativeAdrenoGpuPublished");
            i.providerProperties = o.parentClass && word(parent, CFSTR("vendor-id"), 0x5143) &&
                                   word(parent, CFSTR("device-id"), 0x44050a31);
            if (o.parentClass && IORegistryEntryGetRegistryEntryID(parent, &parentId) == KERN_SUCCESS)
                o.parentId = parentId;
            IOObjectRelease(parent);
        } else o.parentUnavailable = true;
    }
    IOObjectRelease(provider);
    if ((!o.providerClass && !o.parentClass) || o.providerId != o.deviceId) return o;
    // Independently compare with the standalone service candidate. This
    // is a lookup only. No client or connection is created by this probe.
    auto query = IOServiceMatching("NativeAdrenoGpuPublished");
    if (!query) return o;
    const auto first = IOServiceGetMatchingService(kIOMainPortDefault, query);
    if (!first) return o;
    uint64_t selected = 0;
    if (IOObjectConformsTo(first, "NativeAdrenoGpuPublished") &&
        IORegistryEntryGetRegistryEntryID(first, &selected) == KERN_SUCCESS && selected) {
        o.channelId = selected;
        if (selected == (o.providerClass ? o.deviceId : o.parentId)) verifyChildren(first, o);
    }
    IOObjectRelease(first);
    return o;
}

#if defined(XMETAL_SYSTEM_PROBE)
bool publish(NSDictionary *values)
{
    NSData *json = [NSJSONSerialization dataWithJSONObject:values options:NSJSONWritingSortedKeys error:nil];
    return json.length && [json writeToFile:@"system.json" options:NSDataWritingAtomic error:nil];
}

// Only the single-shot RGhA process arms this bound. Prebuild the failure
// record before entering Metal. Never run ObjC or unwind live GPU work in a signal.
volatile sig_atomic_t rgbaTimeoutReady = 0;
void rgbaTimeout(int)
{
    constexpr char failed[] = "{\"scope\":\"default-device-rgha\",\"stage\":\"timeout\",\"status\":14}\n";
    if (!rgbaTimeoutReady || rename(".rgha-timeout.json","system.json"))
        (void)write(STDERR_FILENO,failed,sizeof(failed)-1);
    _exit(PublicWorkFailed);
}
struct Deadline {
    bool armed = false;
    bool start(unsigned seconds = 120) {
        struct sigaction action{};
        action.sa_handler = rgbaTimeout;
        sigemptyset(&action.sa_mask);
        if (sigaction(SIGALRM,&action,nullptr)) return false;
        armed = true;
        alarm(seconds);
        return true;
    }
    void extend(unsigned seconds = 120) {
        if (armed) alarm(seconds);
    }
    bool prepareSnapshot(NSDictionary *snapshot) {
        NSData *data = [NSJSONSerialization dataWithJSONObject:snapshot options:NSJSONWritingSortedKeys error:nil];
        if (!data.length || ![data writeToFile:@".rgha-timeout.json" options:NSDataWritingAtomic error:nil])
            return false;
        rgbaTimeoutReady = 1;
        return true;
    }
    bool prepare(NSString *session) {
        return prepareSnapshot(@{
            @"status": @(int(PublicWorkFailed)), @"stage": @"timeout", @"bootSession": session,
            @"scope": @"default-device-rgha", @"workVerified": @NO,
            @"rgha": @{@"verified": @NO, @"timeout": @YES}
        });
    }
    ~Deadline() {
        if (armed) {
            alarm(0);
            if (rgbaTimeoutReady) unlink(".rgha-timeout.json");
        }
    }
};

struct Advertisement {
    unsigned accelerators = 0, matches = 0;
    bool complete = false;
    constexpr bool ready() const { return complete && matches == 1; }
};
static_assert(Advertisement{2,1,true}.ready() && !Advertisement{1,1,false}.ready());
static_assert(!Advertisement{1,0,true}.ready() && !Advertisement{2,2,true}.ready());

[[maybe_unused]] Advertisement advertised(unsigned attempts=30)
{
    Advertisement seen;
    for (unsigned i = 0; i < attempts; ++i) {
        seen = {};
        io_iterator_t entries = IO_OBJECT_NULL;
        auto query = IOServiceMatching("IOAcceleratorES");
        if (query && IOServiceGetMatchingServices(kIOMainPortDefault, query, &entries) == KERN_SUCCESS && entries) {
            while (auto child = IOIteratorNext(entries)) {
                ++seen.accelerators;
                if (property(child, CFSTR("MetalPluginName"), CFSTR("xMetal")) &&
                    property(child, CFSTR("MetalPluginClassName"), CFSTR("xMetalDevice"))) ++seen.matches;
                IOObjectRelease(child);
            }
            seen.complete = IOIteratorIsValid(entries);
            IOObjectRelease(entries);
            if (seen.ready()) break;
        }
        if (i+1 < attempts) sleep(1);
    }
    return seen;
}
#endif
} // namespace

#if defined(XMETAL_VERIFY_DEVICE_WORK) || defined(XMETAL_SYSTEM_PROBE)
int main(int argc, const char **argv)
#else
int main()
#endif
{
#if defined(XMETAL_SYSTEM_PROBE)
    Deadline deadline;
#endif
    @autoreleasepool {
#if defined(XMETAL_VERIFY_DEVICE_WORK)
        if (argc != 2) return 64;
#endif
#if defined(XMETAL_SYSTEM_PROBE)
        const bool both = argc == 3 && !std::strcmp(argv[1], "--once-drawable");
        const bool rgbaOnly = (argc == 2 || argc == 3) && !std::strcmp(argv[1], "--once-rgha");
        const bool once = rgbaOnly || both || (argc == 3 && !std::strcmp(argv[1], "--once"));
        const bool drawable = both || (argc == 3 && !std::strcmp(argv[1], "--drawable"));
        if (argc != 2 && !once && !drawable) return 64;

        if (rgbaOnly && !deadline.start()) return 74;
        NSString *session = bootSession();
        bool ready = false;
        if (once) {
#if TARGET_OS_IOS && !TARGET_OS_SIMULATOR && !TARGET_OS_MACCATALYST
            if (!rgbaOnly) alarm(120);
            for (unsigned i = 0; chdir("/private/var/mobile/Media"); ++i) {
                if (i == (rgbaOnly ? 30u : 60u)) return 74;
                sleep(1);
            }
            if (mkdir("xMetalWave1", 0755) && errno != EEXIST) return 74;
            int dir = open("xMetalWave1", O_RDONLY | O_NOFOLLOW | O_DIRECTORY);
            if (dir < 0 || fchdir(dir)) return 74;
            close(dir);
            if (rgbaOnly && !deadline.prepare(session)) return 74;
            if (!publish(@{@"status": @(-1), @"stage": @"accelerator", @"bootSession": session})) return 74;
            const auto seen = advertised(30);
            ready = seen.ready();
            if (!ready) {
                if (!publish(@{@"status": @(int(RegistryUnavailable)), @"stage": @"accelerator",
                    @"bootSession": session, @"advertised": @NO, @"accelerators": @(seen.accelerators),
                    @"matchingPlugins": @(seen.matches), @"iteratorValid": @(seen.complete),
                    @"factoryAttempted": @NO, @"factoryIdentityObserved": @NO,
                    @"workAttempted": @NO, @"workVerified": @NO})) return 74;
                return RegistryUnavailable;
            }
            if (rgbaOnly) {
                constexpr NSTimeInterval kMinBootUptime = 100.0;
                if (NSProcessInfo.processInfo.systemUptime < kMinBootUptime) {
                    if (!publish(@{@"status": @(-1), @"stage": @"defer-boot", @"bootSession": session,
                                   @"advertised": @(ready)})) return 74;
                    deadline.extend(120);
                    for (unsigned waited = 0; waited < 115u &&
                         NSProcessInfo.processInfo.systemUptime < kMinBootUptime; ++waited) {
                        sleep(1);
                    }
                }
                deadline.extend(120);
            }
            if (!publish(@{@"status": @(-1), @"stage": @"factory", @"bootSession": session,
                           @"advertised": @(ready)})) return 74;
#else
            return 64;
#endif
        }
#endif
        NSString *className = nil, *bundleName = nil, *imageName = nil;
        Identity identity{};
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        const auto o = observe(device, identity, &className, &bundleName, &imageName);
        constexpr bool ios = TARGET_OS_IOS && !TARGET_OS_SIMULATOR && !TARGET_OS_MACCATALYST;
        const auto link = topology(o, ios);
        const auto status = selection(o, identity, ios);
        // Report only runtime observations. Image names do not authenticate
        // a build, and this process never observes compositor activity.
        NSMutableDictionary *values = [@{
            @"default": @(o.device), @"conforms": @(o.conforms), @"count": @(o.count),
            @"sameId": @(o.sameId), @"registry": @(bool(o.providerId)),
            @"registryMatches": @(o.providerId && o.providerId == o.deviceId),
            @"viaAccelerator": @(link == ProviderMatches && !o.providerClass),
            @"directProvider": @(link == ProviderMatches && o.providerClass),
            @"providerMatches": @(link == ProviderMatches), @"classMatches": @(identity.nameMatches),
            @"class": className ?: @"", @"bundleExecutable": bundleName ?: @"",
            @"runtimeImage": imageName ?: @"", @"classAgrees": @(identity.classAgrees),
            @"declaredMTLDevice": @(identity.declaredMTLDevice),
            @"declaredMTLDeviceSPI": @(identity.declaredSPI),
            @"pluginProperties": @(identity.pluginProperties),
            @"providerProperties": @(identity.providerProperties),
            @"principalClass": @(identity.principalClass),
            @"sameRuntimeClass": @(identity.sameRuntimeClass), @"sameObject": @(identity.sameObject),
            @"scope": @"default-device-only", @"factoryIdentityObserved": @(status == FactoryIdentityObserved),
            @"bundleOwnsImage": @(identity.bundleOwnsImage), @"separateImage": @(identity.separateImage),
            @"channelIDSource": @"first-matching-service", @"channelOpened": @NO,
            @"binaryVerified": @NO, @"rendererSelectionVerified": @NO,
            @"workVerified": @NO, @"presentationVerified": @NO,
            @"status": @(int(status))
        } mutableCopy];
#if TARGET_OS_IOS
        values[@"deviceID"] = @(o.deviceId);
        values[@"selectedServiceID"] = @(o.providerId);
        values[@"providerID"] = @(o.providerClass ? o.providerId : o.parentId);
        values[@"channelID"] = @(o.channelId);
        values[@"parentID"] = @(o.parentId);
        values[@"childID"] = @(o.childId);
#endif
        int code = int(status);
#if defined(XMETAL_SYSTEM_PROBE)
        systemprobe::Gradient result;
        bool attempted = status == FactoryIdentityObserved;
        bool verified = false;
        values[@"scope"] = @"default-device-gradient";
        values[@"bootSession"] = session;
        values[@"advertised"] = @(once ? ready : identity.pluginProperties);
        values[@"factoryStatus"] = @(int(status));
        values[@"workAttempted"] = @(attempted);
        if (rgbaOnly) {
            values[@"scope"] = @"default-device-rgha";
            values[@"stage"] = attempted ? @"rgha" : @"factory";
            if (attempted) {
                values[@"status"] = @(-1);
                if (!publish(values)) return 74;
                code = PublicWorkFailed;
                @try {
                    auto report = systemprobe::rgbaCases(device);
                    values[@"rgha"] = report;
                    values[@"stage"] = report[@"stage"];
                    if ([report[@"verified"] boolValue]) {
                        Identity after{};
                        auto current = MTLCreateSystemDefaultDevice();
                        auto final = observe(current, after, &className, &bundleName, &imageName);
                        verified = current == device && selection(final,after,ios) == FactoryIdentityObserved &&
                                   final.deviceId == o.deviceId && final.parentId == o.parentId;
                        code = verified ? 0 : DeviceChanged;
                        if (!verified) values[@"stage"] = @"identity-changed";
                    }
                } @catch (NSException *exception) {
                    values[@"stage"] = @"exception";
                    values[@"rgha"] = @{@"verified": @NO};
                }
                values[@"status"] = @(code);
                values[@"workVerified"] = @(verified);
                values[@"glassProbe"] = @{@"stage": @"pending", @"verified": @NO};
                if (!publish(values)) return 74;
                NSMutableDictionary *glassTimeout = [values mutableCopy];
                glassTimeout[@"status"] = @(int(PublicWorkFailed));
                glassTimeout[@"stage"] = @"glass-timeout";
                glassTimeout[@"workVerified"] = @NO;
                glassTimeout[@"glassProbe"] = @{@"stage": @"timeout", @"verified": @NO, @"timeout": @YES};
                (void)deadline.prepareSnapshot(glassTimeout);
                @try {
                    values[@"glassProbe"] = systemprobe::glassProbe(device);
                } @catch (NSException *exception) {
                    values[@"glassProbe"] = @{@"stage": @"exception", @"verified": @NO, @"exception": exception.name};
                }
                if (![values[@"glassProbe"][@"verified"] boolValue]) {
                    if (code == 0) code = PublicWorkFailed;
                    verified = false;
                    if ([values[@"stage"] isEqualToString:@"verified"]) values[@"stage"] = @"glassProbe";
                }
            }
            values[@"status"] = @(code);
            values[@"workVerified"] = @(verified);
            return publish(values) ? code : 74;
        }
        if (attempted) {
            values[@"status"] = @(-1);
            values[@"stage"] = @"draw";
            if (once && !publish(values)) return 74;
            code = PublicWorkFailed;
            @try {
                if (systemprobe::draw(device, [NSString stringWithUTF8String:argv[argc-1]], result)) {
                    Identity after{};
                    auto current = MTLCreateSystemDefaultDevice();
                    auto final = observe(current, after, &className, &bundleName, &imageName);
                    verified = current == device && selection(final, after, ios) == FactoryIdentityObserved &&
                               final.deviceId == o.deviceId && final.parentId == o.parentId;
                    code = verified ? 0 : DeviceChanged;
                    if (!verified) result.stage = "identity-changed";
                }
            } @catch (NSException *exception) {
                values[@"exception"] = exception.name;
                values[@"reason"] = exception.reason ?: @"";
            }
        }
        constexpr auto pixels = systemprobe::Gradient::width * systemprobe::Gradient::height;
        [values addEntriesFromDictionary:@{
            @"stage": attempted ? [NSString stringWithUTF8String:result.stage] : @"factory",
            @"workVerified": @(verified), @"workError": @(result.error),
            @"completionTimeout": @(result.timeout), @"width": @(systemprobe::Gradient::width),
            @"height": @(systemprobe::Gradient::height), @"checkedPixels": @(verified ? 2*pixels : 0),
            @"coveredPixels": @(verified ? 2*pixels : 0), @"sourcePixels": @(verified ? pixels : 0),
            @"sourceAndGuardsChecked": @(verified), @"commitNs": @(result.commitNs),
            @"waitNs": @(result.waitNs), @"status": @(code)
        }];
        if (once && !publish(values)) return 74;
        if (verified) {
            values[@"drawable"] = @{@"requested": @(drawable), @"submitted": @NO};
            @try {
                values[@"surface"] = systemprobe::surface(device);
            } @catch (NSException *error) {
                values[@"surface"] = @{@"verified": @NO, @"exception": error.name};
            }
            values[@"runtimeMSL"] = @{@"stage": @"pending", @"verified": @NO};
            if (once && !publish(values)) std::fputs("Failed to publish IOSurface result\n", stderr);
            @try {
                values[@"runtimeMSL"] = systemprobe::runtimeMSL(device);
            } @catch (NSException *error) {
                values[@"runtimeMSL"] = @{@"stage": @"exception", @"verified": @NO, @"exception": error.name};
            }
            values[@"tiles"] = @{@"stage": @"pending", @"verified": @NO};
            if (once && !publish(values)) return 74;
            @try {
                values[@"tiles"] = checkSystemTiles(device, [NSString stringWithUTF8String:argv[argc-1]]);
            } @catch (NSException *error) {
                values[@"tiles"] = @{@"stage": @"exception", @"verified": @NO, @"exception": error.name};
            }
            values[@"glassProbe"] = @{@"stage": @"pending", @"verified": @NO};
            if (once && !publish(values)) return 74;
            @try {
                values[@"glassProbe"] = systemprobe::glassProbe(device);
            } @catch (NSException *error) {
                values[@"glassProbe"] = @{@"stage": @"exception", @"verified": @NO, @"exception": error.name};
            }
            for (NSString *key in @[@"surface", @"runtimeMSL", @"tiles", @"glassProbe"])
                if (![values[key][@"verified"] boolValue]) code = PublicWorkFailed;
            values[@"status"] = @(code);
            if (once && !publish(values)) return 74;
            if (drawable) for (unsigned readback = 0; readback < 2; ++readback) @autoreleasepool {
                NSString *key = readback ? @"drawableReadback" : @"drawable";
                values[key] = @{@"requested": @YES, @"stage": @"layer", @"submitted": @NO};
                if (once && !publish(values)) return 74;
                @try {
                    values[key] = systemprobe::drawable(device,readback);
                } @catch (NSException *error) {
                    values[key] = @{@"requested": @YES, @"submitted": @NO, @"exception": error.name,
                                    @"reason": error.reason ?: @""};
                }
                if (![values[key][@"submitted"] boolValue] || (readback && ![values[key][@"readbackVerified"] boolValue]))
                    code = PublicWorkFailed;
                values[@"status"] = @(code);
                if (once && !publish(values)) return 74;
            }
        }
#endif
#if defined(XMETAL_VERIFY_DEVICE_WORK)
        devicework::Receipt result{};
        const bool admitted = status == FactoryIdentityObserved;
        bool verified = false;
        if (admitted) {
            // Pass the exact instance observed above. No service search or
            // second device factory is allowed to choose the work endpoint.
            if (devicework::run(device, [NSString stringWithUTF8String:argv[1]], result)) {
                Identity after{};
                auto current = MTLCreateSystemDefaultDevice();
                const auto observed = observe(current, after, &className, &bundleName, &imageName);
                verified = selection(observed, after, ios) == FactoryIdentityObserved &&
                           object_getClass(current) == object_getClass(device) &&
                           observed.deviceId == o.deviceId && observed.parentId == o.parentId;
                if (!verified) code = DeviceChanged;
            } else code = PublicWorkFailed;
        }
        values[@"scope"] = @"default-device-offscreen";
        values[@"factoryStatus"] = @(int(status));
        values[@"workAttempted"] = @(admitted);
        values[@"workVerified"] = @(verified);
        values[@"workStage"] = [NSString stringWithUTF8String:result.stage];
        values[@"workError"] = @(result.error);
        values[@"completionTimeout"] = @(result.timedOut);
        values[@"commandsCompleted"] = @(result.completed);
        values[@"guardedBytesCopied"] = @(result.sharedBytes);
        values[@"checkedPixels"] = @(result.pixels);
        values[@"coveredPixels"] = @(result.covered);
        values[@"status"] = @(code);
#endif
        NSData *data = [NSJSONSerialization dataWithJSONObject:values options:NSJSONWritingSortedKeys error:nil];
        if (!data.length || std::fwrite(data.bytes,1,data.length,stdout) != data.length) return 1;
        std::puts("");
        return code;
    }
}
