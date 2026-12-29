#include "UsbPowerPolicy.h"

using namespace infiniti_usb;

static_assert(cableRole(CableRole::unknown, -1) == CableRole::unknown);
static_assert(cableRole(CableRole::unknown, 0) == CableRole::off);
static_assert(cableRole(CableRole::unknown, 1) == CableRole::device);
static_assert(cableRole(ucsiRole(true, true, 1), 0) == CableRole::device);
static_assert(cableRole(ucsiRole(false, false, 0), 1) == CableRole::off);
static_assert(cableRole(ucsiRole(true, false, 1), 1) == CableRole::off);
static_assert(cableRole(ucsiRole(true, true, 2), 1) == CableRole::off);

int main() {}
