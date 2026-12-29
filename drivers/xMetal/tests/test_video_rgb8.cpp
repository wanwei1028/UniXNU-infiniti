// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "../System/Video420.hpp"
#include <cassert>
#include <cstdio>
#include <vector>

int main()
{
    using namespace xmetal::driver::video420;
    static_assert(rgb8Format == 540);
    static_assert(planarFormat(combinedFormat));
    static_assert(planarFormat(rgb8Format));
    static_assert(planarFormat(rgb10Format));

    const size_t w = 64, h = 64;
    const size_t yPitch = 64, uvPitch = 64, rgbaPitch = 256;
    std::vector<uint8_t> yPlane(h * yPitch, 0), uvPlane((h / 2) * uvPitch, 0);
    std::vector<uint8_t> rgba(h * rgbaPitch, 0);

    for (size_t y = 0; y < h; ++y)
        for (size_t x = 0; x < w; ++x)
            yPlane[y * yPitch + x] = uint8_t((x * 3 + y * 5) & 0xffu);
    for (size_t y = 0; y < h / 2; ++y) {
        for (size_t x = 0; x < w / 2; ++x) {
            uvPlane[y * uvPitch + 2 * x] = uint8_t(32 + (x * 7 + y * 3) % 190);      // Cb
            uvPlane[y * uvPitch + 2 * x + 1] = uint8_t(40 + (x * 5 + y * 11) % 180); // Cr
        }
    }

    loadRGB8(yPlane.data(), yPitch, uvPlane.data(), uvPitch, w, h, rgba.data(), rgbaPitch);
    // Corner pixel (0,0): clamped bilinear tap equals (0,0) chroma -> R=Cr(0,0), G=Y(0,0), B=Cb(0,0), A=255.
    assert(rgba[0] == uvPlane[1]);
    assert(rgba[1] == yPlane[0]);
    assert(rgba[2] == uvPlane[0]);
    assert(rgba[3] == 255);

    // Clean tile reload preserves both planes bit-for-bit when loaded=true.
    auto yOrig = yPlane, uvOrig = uvPlane;
    storeRGB8(yPlane.data(), yPitch, uvPlane.data(), uvPitch, w, h, rgba.data(), rgbaPitch, true);
    assert(yPlane == yOrig && uvPlane == uvOrig);

    // Mutate one 32x32 tile (top-left) to constant (R=Cr=200, G=Y=123, B=Cb=77, A=255).
    for (size_t y = 0; y < 32; ++y) {
        for (size_t x = 0; x < 32; ++x) {
            auto *p = &rgba[y * rgbaPitch + 4 * x];
            p[0] = 200;
            p[1] = 123;
            p[2] = 77;
            p[3] = 255;
        }
    }
    storeRGB8(yPlane.data(), yPitch, uvPlane.data(), uvPitch, w, h, rgba.data(), rgbaPitch, true);
    for (size_t y = 0; y < 32; ++y)
        for (size_t x = 0; x < 32; ++x)
            assert(yPlane[y * yPitch + x] == 123);
    for (size_t y = 0; y < 16; ++y) {
        for (size_t x = 0; x < 16; ++x) {
            assert(uvPlane[y * uvPitch + 2 * x] == 77);
            assert(uvPlane[y * uvPitch + 2 * x + 1] == 200);
        }
    }
    // Untouched bottom-right 32x32 tile must remain exact.
    for (size_t y = 32; y < h; ++y)
        for (size_t x = 32; x < w; ++x)
            assert(yPlane[y * yPitch + x] == yOrig[y * yPitch + x]);
    for (size_t y = 16; y < h / 2; ++y)
        for (size_t x = 16; x < w / 2; ++x) {
            assert(uvPlane[y * uvPitch + 2 * x] == uvOrig[y * uvPitch + 2 * x]);
            assert(uvPlane[y * uvPitch + 2 * x + 1] == uvOrig[y * uvPitch + 2 * x + 1]);
        }

    std::puts("PASS RGB8_420_2P (540) unconverted (R=Cr,G=Y,B=Cb,A=255) load/store and clean-tile preservation");
    return 0;
}
