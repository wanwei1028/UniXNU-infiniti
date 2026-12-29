// SPDX-License-Identifier: BSD-2-Clause-Patent
// Count actual A840 packet output; these synthetic register inputs never
// become command buffers or reach IOConnect.
#include "../NativeIB2Capacity.hpp"
#include "A840RenderPass.hpp"
#include <cstdlib>
#include <cstdio>
#include <map>

#define CHECK(x) do { if (!(x)) { std::fprintf(stderr, "line %u %s\n", __LINE__, #x); std::abort(); } } while (false)
namespace d = sm8850gpu::draw;
namespace g = sm8850gpu::graphics;
namespace t = d::transformed;
namespace tg = g::transformed;
using xmetal::driver::ib2Capacity;

namespace {
constexpr uint32_t maximum = d::maxWords - sm8850gpu::context::prefixWords;

void complete(d::detail::Writer &w, bool sample, bool clip)
{
    d::detail::textureTable(w, 0, 0, true);
    d::detail::textureTable(w, sample ? 0x200000000ull : 0);
    for (auto i : {sm8850gpu::pkt7(0x38,3), 0x184u, 1u, 3u}) w.word(i);
    if (clip) for (auto i : xmetal::a8xx::Scissor{}) w.word(i);
}

void simple()
{
    for (unsigned mask = 0; mask < 4; ++mask) {
        d::Commands commands{};
        d::detail::Writer w{commands};
        g::Linkage linkage{};
        for (auto &r : linkage.words) r.reg = 0xa000;
        linkage.words[1].reg = g::vertexProgram - 1;
        linkage.words[4].reg = g::pixelProgram - 1;
        xMetalBinary v{}, f{};
        f.texture_count = mask & 1;
        d::detail::shaders(w, {}, linkage, 0);
        complete(w, f.texture_count, mask & 2);
        const auto capacity = ib2Capacity(v, f, false);
        CHECK(!w.failed && commands.words <= capacity);
        CHECK(capacity == (f.texture_count ? 224u : 210u));
        CHECK(!(mask & 2) || commands.words == capacity);
    }
}

void transformed()
{
    t::Pass pass{};
    t::implementation::Buffers bindings{};
    t::implementation::Uniforms u{};
    uint32_t data[128]{};
    u[0].bytes = data;
    u[0].length = sizeof(data);
    unsigned tested = 0, tight = 0;
    for (uint32_t a = 0; a <= tg::maxAttributes; ++a)
    for (uint32_t varyings = 0; varyings <= XMETAL_IR3_LINK_LIMIT; ++varyings)
    for (uint32_t ranges : {0u, 1u, 4u, 9u, 16u, 32u})
    for (unsigned profile = 0; profile < 4; ++profile) {
        xMetalBinary v{}, f{};
        v.attribute_count = a;
        f.texture_count = profile & 1;
        v.uniform_range_count = ranges;
        f.uniform_range_count = ranges / 2;
        for (auto *stage : {&v, &f}) for (uint32_t i = 0; i < stage->uniform_range_count; ++i) {
            const uint32_t bytes = 16u * (1 + i % 2);
            stage->uniform_ranges[i] = {0, 0, bytes - 2, 32*i, bytes};
        }
        tg::Pipeline pipeline{};
        pipeline.attributeCount = a;
        pipeline.vpc.count = varyings;
        d::Commands commands{};
        d::detail::Writer w{commands};
        uint64_t scratch = 0;
        t::implementation::shaders(w, pass, pipeline, bindings, v, f);
        t::implementation::constants(w, v, u, false, scratch);
        t::implementation::constants(w, f, u, true, scratch);
        complete(w, f.texture_count, profile & 2);
        const auto capacity = ib2Capacity(v, f, true);
        CHECK(!w.failed && commands.words <= capacity && capacity <= maximum);
        if (capacity == commands.words) ++tight;
        ++tested;
    }
    CHECK(tight > 0);
    std::printf("PASS IB2 real emit lengths for 4 plain and %u transformed shapes, %u tight\n", tested, tight);
}

void limits()
{
    xMetalBinary v{}, f{};
    f.uav_count = 3;
    CHECK(ib2Capacity(v,f,true) == maximum);
    f.uav_count = 0;
    v.attribute_count = UINT32_MAX;
    CHECK(ib2Capacity(v,f,true) == maximum);
    v.attribute_count = 0;
    f.uniform_range_count = UINT32_MAX;
    CHECK(ib2Capacity(v,f,true) == maximum);
    f.uniform_range_count = 1;
    f.uniform_ranges[0].constant_bytes = 4096;
    CHECK(ib2Capacity(v,f,true) > 1024 && ib2Capacity(v,f,true) < maximum);
    for (auto bytes : {1u, 3u, uint32_t(d::maxWords * 4), UINT32_MAX - 3, UINT32_MAX}) {
        f.uniform_ranges[0].constant_bytes = bytes;
        CHECK(ib2Capacity(v,f,true) == maximum);
    }
    v.uniform_range_count = f.uniform_range_count = XMETAL_IR3_UNIFORM_RANGES;
    for (auto *stage : {&v, &f})
        for (auto &range : stage->uniform_ranges) range.constant_bytes = UINT32_MAX - 3;
    CHECK(ib2Capacity(v,f,true) == maximum);
}

void storage(unsigned count)
{
    t::Storage view{};
    view.descriptors.bo.gpuAddr = 0x1234567000ull;
    if (count==2) view.packed.bo.handle=2;
    t::Pass pass{};
    pass.storage = &view;
    pass.targetCount = 1;
    tg::Pipeline pipeline{};
    pipeline.vpc.count = XMETAL_IR3_LINK_LIMIT;
    xMetalBinary v{}, f{};
    f.no_early_z = f.has_ssbo = true;
    f.uav_count=count;
    f.texture_count=f.sampler_count=count==2?4:1;
    d::Commands image{};
    d::detail::Writer w{image};
    w.reg(0x8240,{0,0xf000f});
    t::implementation::shaders(w,pass,pipeline,{},v,f);
    complete(w,true,false);
    t::implementation::storageState(w,nullptr);
    CHECK(!w.failed && image.words == ib2Capacity(v,f,true));
    unsigned loads=0, draws=0;
    std::map<unsigned,uint32_t> regs;
    for (size_t i=0;i<image.words;) {
        const auto h=image.commands[i++];
        const unsigned type=h>>28, n=h&(type==4 ? 127 : 16383);
        CHECK((type==4 || type==7) && i+n<=image.words);
        const auto *p=image.commands.data()+i;
        if (type==4) {
            const unsigned reg=(h>>8)&0x3ffff;
            CHECK(reg>=0x8000 && reg+n<=0xb000);
            for (unsigned j=0;j<n;++j) regs[reg+j]=p[j];
        } else if (h==sm8850gpu::pkt7(0x36,3)) {
            CHECK(p[0]==(count==2?0xba0000u:0x7a0000u) && p[1]==0x34567000 && p[2]==0x12);
            ++loads;
        } else if (h==sm8850gpu::pkt7(0x38,3)) {
            CHECK(loads==1 && regs.at(0xab04)==(count==2?0x880900u:0x420300u) && regs.at(0xab09)==count);
            CHECK(regs.at(0xab1a)==0x34567000 && regs.at(0xab1b)==0x12);
            CHECK(regs.at(0x8089)==1 && regs.at(0x8870)==1 && !regs.at(0xa98b) && !regs.at(0x880d));
            ++draws;
        }
        i+=n;
    }
    CHECK(draws==1 && loads==1 && !regs.at(0x8089) && !regs.at(0x8870) && !regs.at(0xab09));
    std::printf("PASS IB2 %u fragment UAVs, late Z, disabled color outputs and state restore\n",count);
}
} // namespace

int main()
{
    simple();
    transformed();
    storage(1);
    storage(2);
    limits();
}
