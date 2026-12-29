#pragma once

namespace infiniti_usb {

enum class CableRole : int { unknown = -1, off, device };

constexpr CableRole ucsiRole(bool connected, bool supportsUsb, int partner)
{
    return connected && supportsUsb && partner == 1 ? CableRole::device : CableRole::off;
}

constexpr CableRole cableRole(CableRole ucsi, int vbus)
{
    if (ucsi != CableRole::unknown) return ucsi;
    if (vbus < 0) return CableRole::unknown;
    return vbus ? CableRole::device : CableRole::off;
}

} // namespace infiniti_usb
