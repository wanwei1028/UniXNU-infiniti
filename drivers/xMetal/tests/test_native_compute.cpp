// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "HostChannel.hpp"
#include "../NativeCompute.hpp"
#include "A840ComputeOracle.hpp"
#include <fstream>
#include <iterator>
#include <thread>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
namespace cs = sm8850gpu::compute;

namespace {
constexpr uint64_t timeoutNs = 300000000;
constexpr uint64_t from = 16, to = 32;
constexpr uint32_t groups = 2;


using xmetal::air::Shader;
using xmetal::air::Stage;
std::unique_ptr<Shader> compile(const char *path, const char *name, Stage stage = Stage::Kernel)
{
    std::ifstream file(path, std::ios::binary);
    std::vector<uint8_t> bytes{std::istreambuf_iterator<char>(file), {}};
    std::string error;
    auto lib = xmetal::air::Library::open(bytes.data(), bytes.size(), error);
    CHECK(lib);
    auto shader = stage == Stage::Kernel ? lib->compileBuffers(cs::targetChip, name, error)
                                         : lib->compile(cs::targetChip, name, stage, 0, error);
    CHECK(shader);
    return shader;
}

// Transport contract only. Capture the real client's exact staged artifacts.
// This channel never evaluates shader instructions or changes either buffer.
struct Inspect final : Channel {
    HostChannel host;
    const Shader &program;
    unsigned notices = 0, inspected = 0, failAllocation = 0;
    bool failCleanup = false;
    Inspect(Events &e, const Shader &p) : host(e), program(p) {}
    IOReturn map(uint32_t token, void **ptr, uint64_t *bytes) override
    {
        return host.map(token, ptr, bytes);
    }
    IOReturn unmap(uint32_t token, void *ptr) override { return host.unmap(token, ptr); }
    IOReturn close() override { return host.close(); }

    void inspectSubmission()
    {
        CHECK(host.busy && host.bos.size() == 5);
        auto buffer = [&](uint64_t handle, uint64_t n, uint32_t access) {
            const auto &b = host.bo(handle);
            CHECK(b.mapped && b.leased && b.permissions == access && b.bytes == 4096);
            return cs::Mapping{this, {handle, b.va, b.bytes}, n, access};
        };
        cs::Image image{};
        const auto codeSize = program.binary().code_bytes;
        const auto threads = program.reduction().threads;
        const uint64_t length = groups * (threads ? threads * 4 : 64 * program.elementBytes());
        const auto &ib = host.ib;
        const auto &d = host.device;
        CHECK(ib.handle == host.events.allocations && ib.iova == host.bo(ib.handle).va);
        CHECK(ib.bytes == sizeof(image.commands));
        const cs::Dispatch req{
            d.chip_id, this, d.va_start, d.va_size,
            buffer(ib.handle - 2, codeSize, 1),
            buffer(ib.handle - 1, sizeof(image.descriptors), 1),
            buffer(ib.handle, sizeof(image.commands), 1),
            buffer(1, length + from, 3), buffer(2, (threads ? groups * 4 : length) + to, 3),
            from, to, {groups, 1, 1}, {threads ? threads : 64u, 1, 1}};
        auto read = [&](auto &out, const cs::Mapping &m) {
            std::memcpy(out.data(), host.translate(m.bo.gpuAddr, sizeof(out), 1), sizeof(out));
        };
        const auto *code = host.translate(req.code.bo.gpuAddr, codeSize, 1);
        CHECK(!std::memcmp(code, program.binary().code, codeSize));
        read(image.descriptors, req.descriptors);
        read(image.commands, req.commands);
        CHECK(xmlcheck::matches(req, image, program));
        if (!inspected) {
            // Every PM4 word and descriptor word, including the prefix and
            // padding, must contribute to the oracle's decision.
            for (auto &word : image.commands) {
                word ^= 1;
                CHECK(!xmlcheck::matches(req, image, program));
                word ^= 1;
            }
            for (auto &word : image.descriptors) {
                word ^= 1;
                CHECK(!xmlcheck::matches(req, image, program));
                word ^= 1;
            }
        }
        for (unsigned i = 1; i <= 2; ++i) {
            const auto &b = host.bo(i);
            const auto *p = static_cast<const uint8_t *>(b.data);
            CHECK(std::all_of(p, p + b.bytes, [i](uint8_t v) { return v == i * 17; }));
        }
        ++inspected;
    }

    static void accepted(void *cookie, uint64_t fence) noexcept
    {
        auto &w = *static_cast<Inspect *>(cookie);
        CHECK(w.host.busy && w.host.events.submissions == fence);
        CHECK(w.host.events.waits + 1 == fence && w.inspected == 2 * fence - 1);
        ++w.notices;
    }

    IOReturn call(uint32_t m, const void *in, size_t n, void *out, size_t len) override
    {
        if (m == NativeAdrenoMethodBoAlloc && host.events.allocations + 1 == failAllocation)
            return kIOReturnNoMemory;
        if (m == NativeAdrenoMethodBoFree && failCleanup) return kIOReturnIOError;
        if (m != NativeAdrenoMethodWaitFence) {
            auto rc = host.call(m, in, n, out, len);
            if (!rc && m == NativeAdrenoMethodSubmit) inspectSubmission();
            return rc;
        }
        // A synthetic wait response tests ownership and error handling only.
        // HostChannel::replay() is for blits. It must not run for compute.
        NativeAdrenoAbiWaitFence wait{};
        CHECK(in && n == sizeof(wait) && !out && !len && host.busy);
        std::memcpy(&wait, in, n);
        CHECK(wait.fence == host.events.submissions && notices == wait.fence);
        inspectSubmission();
        ++host.events.waits;
        if (wait.timeout_ns == 1000) return kIOReturnTimeout;
        CHECK(wait.timeout_ns == timeoutNs);
        if (m == host.failMethod) return kIOReturnIOError;
        host.busy = false;
        host.faults += host.faultOnWait;
        host.suspends += host.suspendOnWait;
        return kIOReturnSuccess;
    }
};

struct Test {
    Events e;
    Inspect *wire;
    std::shared_ptr<Session> session;
    std::unique_ptr<Buffer> src, dst;
    explicit Test(const Shader &p)
    {
        auto channel = std::make_unique<Inspect>(e, p);
        wire = channel.get();
        CHECK(!Session::open(std::move(channel), session));
        const auto threads = p.reduction().threads;
        const uint64_t length = groups * (threads ? threads * 4 : 64 * p.elementBytes());
        CHECK(!session->newBuffer(length + from, src));
        CHECK(!session->newBuffer((threads ? groups * 4 : length) + to, dst));
        for (unsigned i = 1; i <= 2; ++i)
            std::memset(wire->host.bo(i).data, i * 17, wire->host.bo(i).bytes);
    }
    IOReturn dispatch(Completion &r, uint64_t ns = timeoutNs)
    {
        return NativeCompute::execute(*session, wire->program, *src, from, *dst, to,
                                      groups, ns, r, {Inspect::accepted, wire});
    }
    void finish(IOReturn rc = kIOReturnSuccess)
    {
        CHECK(session->close() == kIOReturnBusy);
        src.reset(); dst.reset();
        CHECK(session->close() == rc);
        CHECK(e.closes == 1 && e.maps == e.unmaps);
        CHECK(e.frees + e.abandoned == e.allocations);
        CHECK(rc ? e.abandoned != 0 && !e.queueCloses : e.abandoned == 0 && e.queueCloses == 1);
    }
};

void invalid(const Shader &shader, const Shader &other)
{
    Test t(shader), foreign(shader);
    Completion r{1, 2, 3, true};
    auto reject = [&](const Buffer &a, const Buffer &b, uint64_t x = from, uint64_t y = to,
                      uint32_t grid = groups, uint64_t ns = timeoutNs) {
        CHECK(NativeCompute::execute(*t.session, shader, a, x, b, y, grid, ns, r) == kIOReturnBadArgument);
        CHECK(!r.retired && !r.fence && !r.faults && !r.suspends);
    };
    reject(*foreign.src, *t.dst);
    reject(*t.src, *foreign.dst);
    reject(*t.src, *t.src, 0, 0);
    reject(*t.src, *t.dst, 1);
    if (shader.elementBytes() == 16) {
        reject(*t.src, *t.dst, 4);
        reject(*t.src, *t.dst, from, 4);
        reject(*t.src, *t.dst, from, to, 1u << 22);
    }
    reject(*t.src, *t.dst, from + 4);
    reject(*t.src, *t.dst, from, to + 4);
    reject(*t.src, *t.dst, UINT64_MAX - 3);
    reject(*t.src, *t.dst, from, to, 0);
    reject(*t.src, *t.dst, from, to, 1u << 24);
    reject(*t.src, *t.dst, from, to, 3);
    reject(*t.src, *t.dst, from, to, groups, 999);
    reject(*t.src, *t.dst, from, to, groups, UINT64_MAX);
    CHECK(!NativeCompute::supports(other));
    CHECK(NativeCompute::execute(*t.session, other, *t.src, from, *t.dst, to,
                                 groups, timeoutNs, r) == kIOReturnUnsupported);
    CHECK(t.e.allocations == 2 && !t.e.submissions && !t.wire->notices);
    t.finish(); foreign.finish();
}

void success(const Shader &shader)
{
    Test t(shader);
    CHECK(NativeCompute::supports(shader));
    for (unsigned rollback = 0; rollback < 3; ++rollback) {
        t.wire->failAllocation = t.e.allocations + rollback + 1;
        Completion r{};
        CHECK(t.dispatch(r) == kIOReturnNoMemory && !r.retired && !r.fence);
        CHECK(t.e.allocations == t.e.frees + 2 && !t.e.submissions && !t.wire->notices);
    }
    t.wire->failAllocation = 0;
    auto run = [&] {
        for (unsigned i = 0; i < 8; ++i) {
            Completion r{};
            CHECK(!t.dispatch(r));
            CHECK(r.fence && r.retired && !r.faults && !r.suspends);
        }
    };
    std::thread a(run), b(run);
    a.join(); b.join();
    CHECK(t.e.submissions == 16 && t.e.waits == 16 && t.wire->notices == 16);
    CHECK(t.wire->inspected == 32 && t.e.frees + 2 == t.e.allocations);
    t.finish();
}

void failures(const Shader &shader)
{
    for (unsigned i = 0; i < 9; ++i) {
        Test t(shader);
        auto &h = t.wire->host;
        IOReturn expected = kIOReturnIOError;
        switch (i) {
        case 0: h.failMethod = NativeAdrenoMethodSubmit; break;
        case 1: h.zeroFence = true; expected = kIOReturnBadMessageID; break;
        case 2: expected = kIOReturnTimeout; break;
        case 3: h.faultOnWait = true; expected = kIOReturnAborted; break;
        case 4: h.suspendOnWait = true; expected = kIOReturnAborted; break;
        case 5: h.failMethod = NativeAdrenoMethodWaitFence; break;
        case 6: h.failMethod = NativeAdrenoMethodGetStatus; break;
        case 7: ++h.faults; expected = kIOReturnAborted; break;
        case 8: t.wire->failCleanup = true; break;
        }
        Completion r{};
        CHECK(t.dispatch(r, i == 2 ? 1000 : timeoutNs) == expected);
        CHECK(r.retired == (i == 8));
        CHECK(!t.e.frees && t.e.allocations == 5);
        CHECK(t.wire->notices == unsigned(i >= 2 && i != 6 && i != 7));
        const auto count = t.e.submissions;
        CHECK(t.dispatch(r) == expected && !r.fence && !r.retired && count == t.e.submissions);
        t.finish(expected);
        CHECK(t.e.abandoned == 5);
    }
}
} // namespace

int main(int argc, char **argv)
{
    CHECK(argc == 3 || argc == 7);
    auto other = compile(argv[1], "passVertex", Stage::Vertex);
    auto exercise = [&](const std::unique_ptr<Shader> &p) {
        invalid(*p, *other);
        success(*p);
        failures(*p);
    };
    for (const auto *entry : {"increment", "blendBits", "affine", "selectRange", "swizzle", "scaleBias"})
        exercise(compile(argv[1], entry));
    exercise(compile(argv[2], "increment"));
    exercise(compile(argv[1], "reduce"));
    if (argc == 7)
        for (const auto *entry : {"xorWide", "andHalf", "orFull", "prodQuarter", "reorderedSum"})
            exercise(compile(argv[6], entry));
    for (int arg = 3; arg + 1 < argc; ++arg)
        for (const auto *entry : {"biasWord", "turnWord", "weighted4", "channel4"})
            exercise(compile(argv[arg], entry));
    std::puts("PASS real MTLB to Session wire images, ownership, rollback and wait failures");
    std::puts("Host transport contract only. No GPU result or hardware fence was generated.");
}
