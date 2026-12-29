// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "NativeSession.hpp"
#include "Accelerator.hpp"
namespace xmetal::driver {
IOReturn openAccelerator(const SystemAccelerator &, std::shared_ptr<Session> &);
}
