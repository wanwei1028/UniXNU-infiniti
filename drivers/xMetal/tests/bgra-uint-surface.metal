#include <metal_stdlib>
using namespace metal;

kernel void writeRawBGRA(texture2d<uint, access::write> output [[texture(3)]],
                         uint2 gid [[thread_position_in_grid]])
{
    if (all(gid == uint2(0)))
        output.write(uint4(0x10203040, 0x50607080, 0x90a0b0c0, 0xd0e0f0ff),
                     uint2(output.get_width() - 1, output.get_height() - 1));
}
