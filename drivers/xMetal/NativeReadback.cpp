// SPDX-License-Identifier: BSD-2-Clause-Patent
// Standalone diagnostic. It never opens a service without --copy.
#include "NativeSession.hpp"
#include <cstdio>
#include <cstring>

using namespace xmetal::driver;

static int fail(const char *stage, IOReturn error)
{
    std::fprintf(stderr, "xMetal %s failed 0x%08x\n", stage, unsigned(error));
    return 1;
}

int main(int argc, char **argv)
{
    if (argc != 2 || std::strcmp(argv[1], "--copy")) {
        std::fprintf(stderr, "usage: xMetal-readback --copy\n");
        return 2;
    }
    std::shared_ptr<Session> session;
    if (auto error = openDevice(session)) return fail("open", error);
    const auto chip = session->info().chip_id;
    std::unique_ptr<Buffer> src, dst;
    constexpr size_t words = 1024;
    constexpr size_t length = words * sizeof(uint32_t);
    if (auto error = session->newBuffer(length, src)) return fail("source", error);
    if (auto error = session->newBuffer(length, dst)) return fail("destination", error);
    auto *a = static_cast<uint32_t *>(src->contents());
    auto *b = static_cast<uint32_t *>(dst->contents());
    auto value = [](uint32_t i) { return (i * 0x9e3779b9U) ^ 0x715afd13U; };
    for (uint32_t i = 0; i < words; ++i) {
        a[i] = value(i);
        b[i] = ~value(i);
    }
    const Copy copy{src.get(), 0, dst.get(), 0, length};
    Completion done{};
    const auto result = session->execute(&copy, 1, 1000000000, done);
    std::printf("xMetal chip=%#x fence=%llu retired=%d faults=%llu suspends=%llu\n",
        unsigned(chip), done.fence, int(done.retired), done.faults, done.suspends);
    if (result || !done.retired) return fail("copy", result ? result : kIOReturnNotReady);
    for (uint32_t i = 0; i < words; ++i) {
        if (a[i] != value(i) || b[i] != value(i)) {
            std::fprintf(stderr, "xMetal first mismatched dword=%u\n", i);
            return 1;
        }
    }
    src.reset();
    dst.reset();
    if (auto error = session->close()) return fail("close", error);
    std::puts("xMetal verified 1024 source and destination dwords after fence");
    return 0;
}
