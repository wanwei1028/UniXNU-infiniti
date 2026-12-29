// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "xMetalAir.hpp"
#include <cstdio>
#include <fstream>
#include <iterator>

int main(int argc, const char **argv)
{
    using namespace xmetal::air;
    if (argc != 2) return 2;
    std::ifstream stream(argv[1], std::ios::binary);
    if (!stream) return 2;
    const std::vector<uint8_t> bytes{std::istreambuf_iterator<char>(stream), {}};
    std::string error;
    auto library = Library::open(bytes.data(), bytes.size(), error);
    if (!library) {
        std::fprintf(stderr, "Fixture load failed: %s\n", error.c_str());
        return 2;
    }
    if (!library->compileGraphics(XMETAL_A840_CHIP_ID, "cube_probe_vertex", Stage::Vertex, {}, error)) {
        std::fprintf(stderr, "Cube fixture vertex control failed: %s\n", error.c_str());
        return 2;
    }
    using Sample=InterpolatedLayout::Sample;
    const struct { const char *name; uint8_t shape; bool half, fixed; } fixtures[]{
        {"cube_probe_fragment",Sample::cube,false,false},
        {"cube_array_probe_fragment",Sample::cubeArray,true,true},
        {"cube_query_probe_fragment",Sample::cubeArray,false,false},
        {"cube_face_probe_fragment",0,false,false}
    };
    for (const auto &fixture:fixtures) {
        error.clear();
        auto shader=library->compileGraphics(XMETAL_A840_CHIP_ID,fixture.name,Stage::Fragment,{},error);
        if (!shader) {
            std::fprintf(stderr,"%s: %s\n",fixture.name,error.c_str());
            return 1;
        }
        const auto &layout=shader->interpolated();
        if (layout.sampleCount()!=1 || layout.sample(0).shape!=fixture.shape ||
            layout.halfTexel!=fixture.half || layout.fixedLevelZero!=fixture.fixed ||
            shader->binary().texture_count!=1 || !shader->binary().code_bytes) return 3;
    }
    std::puts("PASS Native Cube/CubeArray, half/float, implicit/explicit LOD and extent queries compile to A840");
}
