// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <IOKit/IOKitLib.h>
#include <CoreFoundation/CFByteOrder.h>
#include <utility>

namespace xmetal::driver {
// Metal passes a borrowed accelerator, not an IOConnect and not an invitation
// to match the first GPU in the registry. Keep the exact child alive for the
// entire lifetime of the device. Keep the provider ID across service open.
template<class Registry>
class Accelerator {
    io_service_t child_ = IO_OBJECT_NULL;
    uint64_t identifier_ = 0, providerID_ = 0;

    // Sample both endpoint identities from this child each time. A later
    // class lookup or an identical name on a replacement cannot suffice.
    static IOReturn inspect(io_service_t child, uint64_t &childID, uint64_t &providerID)
    {
        if (!Registry::isAccelerator(child)) return kIOReturnUnsupported;
        io_service_t parent = IO_OBJECT_NULL;
        if (auto e = Registry::parent(child, &parent)) return e;
        if (!MACH_PORT_VALID(parent)) return kIOReturnNoDevice;
        struct Ref {
            io_service_t value;
            ~Ref() { Registry::release(value); }
        } provider{parent};
        if (parent == child || !Registry::isProvider(parent)) return kIOReturnUnsupported;
        if (auto e = Registry::id(child, &childID)) return e;
        if (auto e = Registry::id(parent, &providerID)) return e;
        if (!childID || !providerID || childID == providerID) return kIOReturnBadMessageID;
        return kIOReturnSuccess;
    }
public:
    Accelerator() = default;
    Accelerator(const Accelerator &) = delete;
    Accelerator &operator=(const Accelerator &) = delete;
    Accelerator(Accelerator &&other) noexcept :
        child_(std::exchange(other.child_, IO_OBJECT_NULL)),
        identifier_(std::exchange(other.identifier_, 0)),
        providerID_(std::exchange(other.providerID_, 0)) {}
    ~Accelerator() { if (child_) Registry::release(child_); }
    io_service_t port() const { return child_; }
    uint64_t registryID() const { return identifier_; }

    IOReturn bind(io_service_t child)
    {
        if (child_ || !MACH_PORT_VALID(child)) return kIOReturnBadArgument;
        if (auto e = Registry::retain(child)) return e;
        uint64_t childID = 0, providerID = 0;
        if (auto e = inspect(child, childID, providerID)) {
            Registry::release(child);
            return e;
        }
        child_ = child;
        identifier_ = childID;
        providerID_ = providerID;
        return kIOReturnSuccess;
    }

    // Check again after opening the service, before publishing the device.
    // Retaining a port keeps it alive but does not freeze the registry.
    IOReturn verify(uint64_t openedID) const
    {
        if (!child_ || !identifier_ || !providerID_) return kIOReturnNotOpen;
        if (openedID != identifier_) return kIOReturnNoDevice;
        uint64_t childID = 0, providerID = 0;
        if (auto e = inspect(child_, childID, providerID)) return e;
        if (childID != identifier_ || providerID != providerID_) return kIOReturnNoDevice;
        return kIOReturnSuccess;
    }
};

struct SystemRegistry {
    static IOReturn retain(io_service_t service) { return IOObjectRetain(service); }
    static void release(io_service_t service) { IOObjectRelease(service); }
    static bool dpuUbwcDisabled(io_service_t service)
    {
        // Absent or unreadable properties (including older kernels) retain probes.
        return matches(service, CFSTR("InfinitiDpuUbwcDisabled"), CFSTR("1"));
    }
    static bool tileStats(io_service_t service)
    {
        return matches(service, CFSTR("InfinitiGpuTileStats"), CFSTR("1"));
    }
    static bool isAccelerator(io_service_t service)
    {
        return IOObjectConformsTo(service, "IOAcceleratorES") &&
            matches(service, CFSTR("MetalPluginName"), CFSTR("xMetal")) &&
            matches(service, CFSTR("MetalPluginClassName"), CFSTR("xMetalDevice"));
    }
    static IOReturn parent(io_service_t service, io_service_t *provider)
    {
        return IORegistryEntryGetParentEntry(service, kIOServicePlane, provider);
    }
    static bool isProvider(io_service_t provider)
    {
        return IOObjectConformsTo(provider, "NativeAdrenoGpuPublished");
    }
    static IOReturn id(io_service_t service, uint64_t *result)
    {
        return IORegistryEntryGetRegistryEntryID(service, result);
    }
private:
    static bool matches(io_service_t service, CFStringRef key, CFStringRef value)
    {
        auto prop = IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0);
        if (!prop) return false;
        bool same = CFGetTypeID(prop) == CFStringGetTypeID() && CFEqual(prop, value);
        CFRelease(prop);
        return same;
    }
};

using SystemAccelerator = Accelerator<SystemRegistry>;
} // namespace xmetal::driver
