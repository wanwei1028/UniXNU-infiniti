// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <TargetConditionals.h>
#if !TARGET_OS_OSX
#error Host test transport must never be linked to the phone
#endif
#include "../NativeSession.hpp"
#include <chrono>
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <vector>

#define CHECK(x) do { if (!(x)) { std::fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); std::abort(); } } while (0)

namespace xmetal::driver::test {

// Per-channel lifetime. An asynchronous close can race the process's
// global destructors, so no static synchronization may be used here.
class CloseSignal {
    std::mutex lock_;
    std::condition_variable changed_;
    bool closed_ = false;
public:
    void signal()
    {
        std::lock_guard<std::mutex> lock(lock_);
        closed_ = true;
        changed_.notify_all();
    }
    bool wait()
    {
        std::unique_lock<std::mutex> lock(lock_);
        return changed_.wait_for(lock, std::chrono::seconds(5), [&] { return closed_; });
    }
};

struct Events {
    unsigned allocations = 0, frees = 0, maps = 0, unmaps = 0, submissions = 0;
    unsigned waits = 0, queueCloses = 0, closes = 0, abandoned = 0;
    uint64_t lastVA = 0;

    // waitUntilCompleted covers GPU retirement and completion handlers.
    // Dispatch may still retain the block (and its queue/device/session).
    // Observe actual teardown before inspecting these stack-backed counters.
    // Keep Events copyable for the snapshots used by other host tests.
    std::shared_ptr<CloseSignal> closed = std::make_shared<CloseSignal>();
    bool waitForClose() const { return closed->wait(); }
};

// Observed boot 76 device, with a deliberately narrower per-client aperture.
struct HostChannel final : Channel {
    NativeAdrenoAbiParams params{2, 39, 36, 0x11b, 1 << 20};
    NativeAdrenoAbiDeviceInfo device{0x44050a31, 0x1200000, 0x4000000, 0x1fffffffff000ULL,
        0x200000000, 2 << 20, 16, 6, 1, 6, NativeAdrenoDeviceClientIova, 0};
    uint64_t entry = UINT64_C(0x102030405060708);
    uint64_t registryID() const override { return entry; }
    uint32_t failMethod = 0;
    bool failMap = false, failUnmap = false, wrongVA = false, wrongSize = false;
    bool zeroFence = false, faultOnWait = false, suspendOnWait = false;
    bool busy = false, queue = false;
    uint64_t faults = 0, suspends = 0;
    uint64_t timestamp = 0;
    NativeAdrenoAbiSubmitBuffer ib{};
    NativeAdrenoAbiSubmit batch{};
    bool allowBatch = false;
    bool allowPrivateBuffers = false;
    Events &events;

    struct Object {
        uint64_t va = 0, bytes = 0;
        uint32_t permissions = 0;
        bool leased = false, mapped = false;
        void *data = nullptr;
        ~Object() { std::free(data); }
    };
    std::map<uint32_t, Object> bos;
    explicit HostChannel(Events &e) : events(e) {}
    Object &bo(uint64_t handle)
    {
        CHECK(handle && handle <= UINT32_MAX && bos.count(handle));
        return bos.at(handle);
    }
    // Test-only access to backing pages after the client has relinquished
    // its mapping. Decode the launch register instead of assuming handle order.
    Object &program(const NativeAdrenoAbiSubmitBuffer &cmd, uint32_t reg)
    {
        auto &ib = bo(cmd.handle);
        const uint32_t n = reg == 0xa9b3 ? 7 : 3;
        const auto header = 0x40000000u | (uint32_t(!__builtin_parity(reg)) << 27) |
                            (reg << 8) | (uint32_t(!__builtin_parity(n)) << 7) | n;
        CHECK(ib.data && ib.va == cmd.iova && ib.bytes >= cmd.bytes && !(cmd.bytes & 3));
        auto *data = static_cast<const uint32_t *>(ib.data);
        for (size_t i = 0; i + n < cmd.bytes / 4; ++i) {
            if (data[i] != header) continue;
            const auto va = data[i+2] | uint64_t(data[i+3]) << 32;
            for (auto &[handle, b] : bos) if (b.va == va) {
                CHECK(handle != cmd.handle && b.permissions == 1 && !b.mapped && !b.leased && b.data);
                return b;
            }
            std::abort();
        }
        std::abort();
    }
    IOReturn map(uint32_t token, void **address, uint64_t *bytes) override
    {
        auto &b = bo(token);
        CHECK(b.leased && !b.mapped);
        if (failMap) return kIOReturnNoMemory;
        b.mapped = true;
        *address = b.data;
        *bytes = b.bytes - unsigned(wrongSize);
        ++events.maps;
        return kIOReturnSuccess;
    }
    IOReturn unmap(uint32_t token, void *address) override
    {
        auto &b = bo(token);
        CHECK(b.mapped && b.leased && address == b.data);
        if (failUnmap) return kIOReturnIOError;
        b.mapped = false;
        ++events.unmaps;
        return kIOReturnSuccess;
    }
    IOReturn close() override
    {
        events.abandoned = unsigned(bos.size());
        bos.clear();
        ++events.closes;
        auto notification = events.closed;
        notification->signal(); // No stack-backed counter access after notification.
        return kIOReturnSuccess;
    }
    uint8_t *translate(uint64_t address, uint64_t bytes, uint32_t permissions)
    {
        for (auto &[id, b] : bos) {
            if (!b.va || address < b.va || address - b.va >= b.bytes) continue;
            CHECK(b.permissions == permissions);
            CHECK((b.leased && b.mapped) || (allowPrivateBuffers && permissions==3 && !b.leased && !b.mapped));
            CHECK(bytes <= b.bytes - (address - b.va));
            return static_cast<uint8_t *>(b.data) + (address - b.va);
        }
        std::abort();
    }
    // Independently decode the wire image only when the fence retires.
    void replay() { CHECK(batch.buffer_count == 1); replay(ib); }
    void replay(const NativeAdrenoAbiSubmitBuffer &ib)
    {
        CHECK(ib.iova == bo(ib.handle).va && ib.bytes && ib.bytes % 28 == 0);
        auto *p = reinterpret_cast<uint32_t *>(translate(ib.iova, ib.bytes, 1));
        for (size_t i = 0; i < ib.bytes / 28; ++i, p += 7) {
            CHECK(p[0] == 0x70758005 && p[1] && p[1] <= 1024 && p[6] == 0x70928000);
            const uint64_t src = p[2] | (uint64_t(p[3]) << 32);
            const uint64_t dst = p[4] | (uint64_t(p[5]) << 32);
            const size_t n = p[1] * 4;
            std::memcpy(translate(dst, n, 3), translate(src, n, 3), n);
        }
    }
    IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t m) override
    {
        CHECK(bool(in) == bool(n) && bool(out) == bool(m));
        if (method == failMethod) return kIOReturnIOError;
        auto input = [&](auto &value) {
            CHECK(n == sizeof(value));
            std::memcpy(&value, in, n);
        };
        auto reply = [&](const auto &value) {
            CHECK(m == sizeof(value));
            std::memcpy(out, &value, m);
        };
        switch (method) {
        case NativeAdrenoMethodQuery:
            CHECK(!n); reply(params); break;
        case NativeAdrenoMethodGetDeviceInfo:
            CHECK(!n); reply(device); break;
        case NativeAdrenoMethodGetTimestamp:
            CHECK(!n); reply(NativeAdrenoAbiTimestamp{timestamp}); break;
        case NativeAdrenoMethodGetStatus:
            CHECK(!n); reply(NativeAdrenoAbiStatus{faults, suspends}); break;
        case NativeAdrenoMethodCreateQueue: {
            NativeAdrenoAbiQueue q{}; input(q);
            CHECK(!q.queue && !queue);
            queue = true;
            reply(NativeAdrenoAbiQueueReply{71});
            break;
        }
        case NativeAdrenoMethodCloseQueue: {
            NativeAdrenoAbiQueue q{}; input(q);
            CHECK(q.queue == 71 && queue && !busy && !m);
            ++events.queueCloses;
            queue = false;
            break;
        }
        case NativeAdrenoMethodBoAlloc: {
            NativeAdrenoAbiBoAlloc a{}; input(a);
            CHECK(a.bytes && !(a.bytes % 4096) && a.bytes <= params.max_bo_bytes);
            CHECK(a.align_log2 == 12 && !a.contiguous);
            auto &b = bos[++events.allocations];
            b.bytes = a.bytes;
            CHECK(posix_memalign(&b.data, 4096, b.bytes) == 0);
            std::memset(b.data, 0, b.bytes);
            reply(NativeAdrenoAbiBoAllocReply{events.allocations});
            break;
        }
        case NativeAdrenoMethodBoMap: {
            NativeAdrenoAbiBoMap a{}; input(a);
            auto &b = bo(a.handle);
            CHECK(!b.va && !(a.iova % 4096) && a.iova >= device.va_start);
            CHECK(a.iova + b.bytes <= device.va_start + device.va_size);
            CHECK(((a.writeback == 1 && a.shareability == 3) || (a.writeback == 2 && a.shareability == 2)) && !a.reserved);
            for (const auto &[id, other] : bos)
                CHECK(!other.va || a.iova >= other.va + other.bytes || a.iova + b.bytes <= other.va);
            events.lastVA = b.va = a.iova;
            b.permissions = a.permissions;
            reply(NativeAdrenoAbiBoMapReply{a.iova + (wrongVA ? 4096 : 0)});
            break;
        }
        case NativeAdrenoMethodBoCpuMap: {
            NativeAdrenoAbiBoCpuMap a{}; input(a);
            auto &b = bo(a.handle);
            CHECK(b.va && !b.leased);
            b.leased = true;
            reply(NativeAdrenoAbiBoCpuMapReply{uint32_t(a.handle), 0, b.bytes});
            break;
        }
        case NativeAdrenoMethodBoCpuUnmap: {
            NativeAdrenoAbiBoCpuUnmap a{}; input(a);
            auto &b = bo(a.handle);
            CHECK(!m && !a.reserved && a.token == a.handle && b.leased && !b.mapped);
            b.leased = false;
            break;
        }
        case NativeAdrenoMethodBoFree: {
            NativeAdrenoAbiBoFree a{}; input(a);
            auto &b = bo(a.handle);
            CHECK(!b.leased && !b.mapped && !busy && !m);
            bos.erase(a.handle);
            ++events.frees;
            break;
        }
        case NativeAdrenoMethodSubmit: {
            NativeAdrenoAbiSubmit a{}; input(a);
            CHECK(!busy && queue && a.queue == 71 && a.buffer_count && a.buffer_count <= NativeAdrenoAbiMaxBuffers);
            CHECK(allowBatch || a.buffer_count == 1);
            for (unsigned i = 0; i < NativeAdrenoAbiMaxBuffers; ++i) {
                const auto &b = a.buffers[i];
                if (i >= a.buffer_count) {
                    CHECK(!b.handle && !b.bytes && !b.iova);
                    continue;
                }
                CHECK(b.bytes && !(b.bytes & 3) && b.bytes <= 0xfffffu * 4u && b.iova == bo(b.handle).va);
                CHECK(translate(b.iova, b.bytes, 1));
                for (unsigned j = 0; j < i; ++j)
                    CHECK(a.buffers[j].handle != b.handle && a.buffers[j].iova != b.iova);
            }
            batch = a;
            CHECK(!a.reserved && !a.wait_fence && !a.wait_timeout_ns);
            ib = a.buffers[0];
            busy = true;
            ++events.submissions;
            reply(NativeAdrenoAbiSubmitReply{zeroFence ? 0 : events.submissions});
            break;
        }
        case NativeAdrenoMethodWaitFence: {
            NativeAdrenoAbiWaitFence a{}; input(a);
            CHECK(!m && busy && a.fence == events.submissions && a.timeout_ns >= 1000);
            ++events.waits;
            if (a.timeout_ns == 1000) return kIOReturnTimeout;
            replay();
            busy = false;
            faults += faultOnWait;
            suspends += suspendOnWait;
            break;
        }
        default: std::abort();
        }
        return kIOReturnSuccess;
    }
};

} // namespace xmetal::driver::test
