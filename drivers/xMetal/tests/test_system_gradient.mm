// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "SystemProbe.hpp"
#include <cassert>
#include <cstdio>
#include <cstring>
#include <initializer_list>

int main(int argc, char **argv)
{
    @autoreleasepool {
        assert(argc == 2);
        auto device = MTLCreateSystemDefaultDevice();
        systemprobe::Gradient result;
        assert(device && !systemprobe::draw(device, @"/dev/null", result));
        assert(!std::strcmp(result.stage, "library"));
        assert(systemprobe::draw(device, [NSString stringWithUTF8String:argv[1]], result));
        assert(!std::strcmp(result.stage, "verified") && !result.timeout && !result.error);
        assert(result.commitNs && result.waitNs);
        std::printf("PASS macOS %s dual gradient %u pixels, source and guards\n",
                    device.name.UTF8String, 2 * result.width * result.height);
        auto surface = systemprobe::surface(device);
        std::printf("macOS IOSurface %s\n", surface.description.UTF8String);
        assert([surface[@"verified"] boolValue] && [surface[@"packedVerified"] boolValue]);
        auto rgba = systemprobe::rgba(device);
        std::printf("macOS RGhA %s\n", rgba.description.UTF8String);
        assert([rgba[@"verified"] boolValue] && [rgba[@"cases"] count] == 21);
        unsigned fractions = 0;
        for (NSDictionary *row in rgba[@"cases"]) {
            assert([row[@"verified"] boolValue] && [row[@"commandStatus"] integerValue] == MTLCommandBufferStatusCompleted);
            assert([row[@"cgCenter"] boolValue] == ![row[@"pattern"] isEqualToString:@"hollow"]);
            assert([row[@"rawCenter"] boolValue] == [row[@"cgCenter"] boolValue]);
            if ([row[@"pattern"] isEqualToString:@"fraction"]) {
                assert([row[@"centerHalfBits"] unsignedIntValue] == 0x3900);
                ++fractions;
            }
        }
        assert(fractions == 4);
        constexpr unsigned expected[] = {0x3900,0x3980,0x3b00,0x3a80};
        for (unsigned i=0; i<4; ++i) {
            NSDictionary *row = rgba[@"cases"][16+i];
            const unsigned side = i<2 ? 42 : 68;
            assert([row[@"pattern"] isEqualToString:i&1 ? @"linearOver" : @"sourceOver"]);
            assert([row[@"side"] unsignedIntValue] == side && [row[@"srcSide"] unsignedIntValue] == side/2);
            assert([row[@"centerHalfBits"] unsignedIntValue] == expected[i]);
            assert([row[@"nonzeroAlpha"] unsignedIntValue] == side*side);
            assert(![row[@"paddingChanges"] unsignedIntValue] && ![row[@"mismatchedPixels"] unsignedIntValue]);
        }
        NSDictionary *stencilRow = rgba[@"cases"][20];
        assert([stencilRow[@"pattern"] isEqualToString:@"stencilFetch"]);
        assert([stencilRow[@"side"] unsignedIntValue] == 64 && [stencilRow[@"centerHalfBits"] unsignedIntValue] == 0x3a00);
        assert([stencilRow[@"nonzeroAlpha"] unsignedIntValue] == 1024 &&
               ![stencilRow[@"paddingChanges"] unsignedIntValue] && ![stencilRow[@"mismatchedPixels"] unsignedIntValue]);
        NSDictionary *glass = rgba[@"glassProbe"];
        assert(glass && [glass[@"verified"] boolValue]);
        for (NSString *k in @[@"rg16Uint", @"bgraFetch", @"mipmaps", @"depth32Stencil8", @"rgba16Unorm"])
            assert([glass[k][@"verified"] boolValue]);
        std::puts("PASS macOS glassProbe (RG16Uint, BGRA8 fetch, mipmaps, Depth32Float_Stencil8, RGBA16Unorm)");
        auto runtime = systemprobe::runtimeMSL(device);
        std::printf("macOS runtime MSL %s\n", runtime.description.UTF8String);
        assert([runtime[@"verified"] boolValue] && [runtime[@"checkedValues"] unsignedIntValue] == 256);
        for (bool readback : {false,true}) @autoreleasepool {
            auto frame = systemprobe::drawable(device,readback);
            std::printf("macOS detached drawable %s\n", frame.description.UTF8String);
            assert([frame[@"submitted"] boolValue] && ![frame[@"presentationVerified"] boolValue]);
            assert([frame[@"width"] unsignedIntValue] == 256 && [frame[@"height"] unsignedIntValue] == 128);
            assert([frame[@"framebufferOnly"] boolValue] == !readback);
            if (readback) assert([frame[@"readbackVerified"] boolValue]);
        }
    }
}
