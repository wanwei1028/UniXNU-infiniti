// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "NativeSession.hpp"
#include <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <new>
#if defined(XMETAL_DRIVER_BUNDLE)
#include "System/Driver.hpp"
#endif

namespace xmetal::driver {
namespace {
// NativeAdrenoPublish.cpp, NativeAdrenoGpuPublished::newUserClient.
constexpr uint32_t pluginOpenType = 0x4147;
static_assert(sizeof(NativeAdrenoAbiParams) == 24);
static_assert(sizeof(NativeAdrenoAbiDeviceInfo) == 64);
static_assert(sizeof(NativeAdrenoAbiSubmit) == 3104);

class IOKitChannel final : public Channel {
    io_connect_t connection_ = IO_OBJECT_NULL;
    uint64_t registryID_ = 0;
    bool tileStats_ = false;
public:
    ~IOKitChannel() override { close(); }
    uint64_t registryID() const override { return registryID_; }
    bool tileStats() const override { return tileStats_; }
    // NativeAdrenoPublish::runCore sleeps outside the service lock. Session
    // keeps the port open until all outstanding waits have returned.
    bool concurrentWait() const override { return true; }
    bool poolTransientBOs() const override { return true; }
    bool hardwareFifo() const override { return true; }
    bool mergeHardwareSegments() const override { return true; }
    bool poolOwnedBuffers() const override { return true; }
    bool submitManifest() const override { return true; }
    bool supportsSetPriority() const override { return true; }
    size_t flightWindow() const override { return Session::maxFlightLimit; }
#if defined(XMETAL_DRIVER_BUNDLE)
    IOReturn connect(const SystemAccelerator &accelerator)
    {
        if (!accelerator.port() || !accelerator.registryID()) return kIOReturnBadArgument;
        const auto status = openBound(accelerator.port(), accelerator.registryID());
        if (!status) tileStats_ = SystemRegistry::tileStats(accelerator.port());
        return status;
    }
#else
    IOReturn connect()
    {
        auto match = IOServiceMatching("NativeAdrenoGpuPublished");
        if (!match) return kIOReturnNoMemory;
        const auto provider = IOServiceGetMatchingService(kIOMainPortDefault, match);
        if (!provider) return kIOReturnNoDevice;
        // Query the exact object we are about to open, before releasing it.
        // A later lookup by class could identify a different service.
        uint64_t id = 0;
        const auto lookup = IORegistryEntryGetRegistryEntryID(provider, &id);
        if (lookup || !id) {
            IOObjectRelease(provider);
            return lookup ? lookup : kIOReturnBadMessageID;
        }
        const auto status = openBound(provider, id);
        IOObjectRelease(provider);
        return status;
    }
#endif
    IOReturn openBound(io_service_t service, uint64_t identifier)
    {
        io_connect_t port = IO_OBJECT_NULL;
        const auto error = IOServiceOpen(service, mach_task_self(), pluginOpenType, &port);
        if (error) return error;
        if (!MACH_PORT_VALID(port)) return kIOReturnNotOpen;
        connection_ = port;
        registryID_ = identifier;
        return kIOReturnSuccess;
    }
    IOReturn call(uint32_t method, const void *input, size_t inSize,
                  void *output, size_t outSize) override
    {
        size_t returned = outSize;
        const auto error = IOConnectCallStructMethod(connection_, method, input, inSize,
                                                     output, outSize ? &returned : nullptr);
        if (error) return error;
        return returned == outSize ? kIOReturnSuccess : kIOReturnUnderrun;
    }
    IOReturn map(uint32_t token, void **address, uint64_t *bytes) override
    {
        mach_vm_address_t start = 0;
        mach_vm_size_t length = 0;
        const auto error = IOConnectMapMemory64(connection_, token, mach_task_self(), &start,
                                                &length, kIOMapAnywhere);
        if (error) return error;
        *address = reinterpret_cast<void *>(start);
        *bytes = length;
        return kIOReturnSuccess;
    }
    IOReturn unmap(uint32_t token, void *address) override
    {
        return IOConnectUnmapMemory64(connection_, token, mach_task_self(),
                                      reinterpret_cast<mach_vm_address_t>(address));
    }
    IOReturn close() override
    {
        if (!connection_) return kIOReturnSuccess;
        const auto port = connection_;
        connection_ = IO_OBJECT_NULL;
        return IOServiceClose(port);
    }
};
} // namespace

#if defined(XMETAL_DRIVER_BUNDLE)
IOReturn openAccelerator(const SystemAccelerator &accelerator, std::shared_ptr<Session> &out)
#else
IOReturn openDevice(std::shared_ptr<Session> &out)
#endif
{
    if (out) return kIOReturnBadArgument;
    auto channel = std::unique_ptr<IOKitChannel>(new (std::nothrow) IOKitChannel);
    if (!channel) return kIOReturnNoMemory;
#if defined(XMETAL_DRIVER_BUNDLE)
    if (const auto error = channel->connect(accelerator)) return error;
#else
    if (const auto error = channel->connect()) return error;
#endif
    return Session::open(std::move(channel), out);
}
} // namespace xmetal::driver
