// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "System/Accelerator.hpp"
#include <cassert>
#include <cstdio>

namespace {
enum class Fail {
    None, Retain, Child, Parent, Invalid, Same, Provider, ChildID, ParentID,
    ZeroChild, ZeroParent, SameID, ChangedChild, ChangedParent, End
};

struct Registry {
    static inline Fail fail = Fail::None;
    static inline int live[4] = {};
    static inline unsigned retains = 0, parents = 0;
    static IOReturn retain(io_service_t s)
    {
        ++retains;
        assert(s == 1 && !live[s]);
        if (fail == Fail::Retain) return kIOReturnNoResources;
        ++live[s];
        return kIOReturnSuccess;
    }
    static void release(io_service_t s)
    {
        assert(s && s <= 2 && live[s] > 0);
        --live[s];
    }
    static bool isAccelerator(io_service_t s)
    {
        assert(s == 1 && live[s]);
        return fail != Fail::Child;
    }
    static IOReturn parent(io_service_t s, io_service_t *out)
    {
        ++parents;
        assert(s == 1 && live[s] && !*out);
        if (fail == Fail::Parent) return kIOReturnNotFound;
        if (fail == Fail::Invalid) return kIOReturnSuccess;
        *out = fail == Fail::Same ? 1 : 2;
        ++live[*out];
        return kIOReturnSuccess;
    }
    static bool isProvider(io_service_t s)
    {
        assert(s == 2 && live[1] && live[2]);
        return fail != Fail::Provider;
    }
    static IOReturn id(io_service_t s, uint64_t *result)
    {
        assert(live[1] == 1 && live[2] == 1 && !*result);
        if ((s == 1 && fail == Fail::ChildID) || (s == 2 && fail == Fail::ParentID))
            return kIOReturnNotOpen;
        if ((s == 1 && fail == Fail::ZeroChild) || (s == 2 && fail == Fail::ZeroParent))
            return kIOReturnSuccess;
        *result = fail == Fail::SameID ? 1 : (uint64_t(s) << 48) + 7;
        // Keep the low halves identical: never truncate registry IDs.
        if ((s == 1 && fail == Fail::ChangedChild) || (s == 2 && fail == Fail::ChangedParent))
            *result += uint64_t(1) << 32;
        return kIOReturnSuccess;
    }
};
}

int main()
{
    using A = xmetal::driver::Accelerator<Registry>;
    for (unsigned n = 0; n < 512; ++n) {
        for (int f = 1; f < int(Fail::ChangedChild); ++f) {
            Registry::fail = Fail(f);
            auto retained = Registry::retains;
            auto parents = Registry::parents;
            {
                A a;
                assert(a.bind(MACH_PORT_NULL) == kIOReturnBadArgument);
                assert(a.bind(MACH_PORT_DEAD) == kIOReturnBadArgument);
                assert(Registry::retains == retained);
                assert(a.bind(1) != kIOReturnSuccess);
                assert(!a.port() && !a.registryID());
                assert(!Registry::live[1] && !Registry::live[2]);
                assert(Registry::parents == parents + (f > int(Fail::Child)));
                Registry::fail = Fail::None;
                assert(a.bind(1) == kIOReturnSuccess);
                assert(Registry::live[1] == 1 && Registry::live[2] == 0);
                A b(std::move(a));
                assert(!a.port() && !a.registryID());
                assert(b.port() == 1 && b.registryID() == ((uint64_t(1) << 48) + 7));
                assert(b.bind(1) == kIOReturnBadArgument);
                const uint64_t id = b.registryID();
                assert(a.verify(id) == kIOReturnNotOpen);
                assert(!b.verify(id));
                assert(b.verify(0) == kIOReturnNoDevice);
                assert(b.verify(id + (uint64_t(1) << 32)) == kIOReturnNoDevice);
                for (int i = int(Fail::Child); i < int(Fail::End); ++i) {
                    Registry::fail = Fail(i);
                    assert(b.verify(id) != kIOReturnSuccess);
                    assert(Registry::live[1] == 1 && Registry::live[2] == 0);
                }
                Registry::fail = Fail::None;
                assert(!b.verify(id));
                assert(Registry::retains == retained + 2);
            }
            assert(!Registry::live[1] && !Registry::live[2]);
        }
    }
    std::printf("PASS %u accelerator failure and rebind cases\n", 512 * (unsigned(Fail::ChangedChild) - 1));
    // Verify complete bind -> open(DeviceInfo chip check) -> verify identity chain rejects every mismatch.
    constexpr uint32_t expectedChip = 0x44050a31u;
    auto openChain = [&](Fail postFail, uint32_t reportedChip, bool infoOK) -> IOReturn {
        Registry::fail = Fail::None;
        A acc;
        if (auto e = acc.bind(1)) return e;
        if (!infoOK) return kIOReturnIOError;
        if (reportedChip != expectedChip) return kIOReturnUnsupported;
        Registry::fail = postFail;
        return acc.verify(acc.registryID());
    };
    assert(openChain(Fail::None, expectedChip, true) == kIOReturnSuccess);
    assert(openChain(Fail::None, expectedChip, false) == kIOReturnIOError);
    assert(openChain(Fail::None, 0x44050a01u, true) == kIOReturnUnsupported);
    assert(openChain(Fail::Provider, expectedChip, true) != kIOReturnSuccess);
    assert(openChain(Fail::Child, expectedChip, true) != kIOReturnSuccess);
    assert(openChain(Fail::ChangedChild, expectedChip, true) != kIOReturnSuccess);
    assert(openChain(Fail::ChangedParent, expectedChip, true) != kIOReturnSuccess);
    assert(!Registry::live[1] && !Registry::live[2]);
    std::puts("PASS mock accelerator bind/DeviceInfo/re-verify identity chain rejects (production Session::open covered by test_session)");
}
