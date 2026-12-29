// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <mach/mach.h>
#include <mach/vm_purgable.h>

namespace xmetal::driver {

// Only query after validating a single live, writable anonymous object
// covering the whole export. A failed IOSurface query does not imply
// that this VM object is non-purgeable.
struct ExportVMState {
    kern_return_t result = -1;
    int state = -1;

    bool permitsTransfer() const noexcept
    {
        // GET_STATE on a verified, non-null VM_PURGABLE_DENY object returns
        // KERN_INVALID_ARGUMENT. On success the returned state is required.
        return result == KERN_INVALID_ARGUMENT ||
               (result == KERN_SUCCESS && state == VM_PURGABLE_NONVOLATILE);
    }

    bool check(vm_address_t address) noexcept
    {
        state = -1;
        result = vm_purgable_control(mach_task_self(), address, VM_PURGABLE_GET_STATE, &state);
        return permitsTransfer();
    }
};
} // namespace xmetal::driver
