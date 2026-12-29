// SPDX-License-Identifier: BSD-2-Clause-Patent
// Verify that every measured preset still resolves after merging cache sets.
#include "StageDiagnostics.hpp"
#include <filesystem>
#include <fstream>
#include <iostream>
#include <iterator>

using namespace xmetal::profiles;
namespace air=xmetal::air;
namespace fs=std::filesystem;

int main(int argc,char **argv)
{
    if (argc!=6 || fs::exists(argv[4])) return 2;
    std::ifstream file(argv[1],std::ios::binary);
    std::vector<uint8_t> bytes(std::istreambuf_iterator<char>{file},{});
    std::string reason;
    auto lib=air::Library::open(bytes.data(),bytes.size(),reason);
    if (!lib || !lib->enableGraphicsCache(argv[4],{argv[3]})) return 1;
    std::ifstream input(argv[2],std::ios::binary);
    size_t count=0;
    while (input.peek()!=EOF) {
        uint32_t h[2]{};
        if (!input.read(reinterpret_cast<char *>(h),sizeof(h)) || h[0]!=magic ||
            h[1]<header+trailer || h[1]>header+6*60+trailer) return 1;
        Words w(h[1]);
        w[0]=h[0];
        w[1]=h[1];
        QuartzPreset preset;
        if (!input.read(reinterpret_cast<char *>(w.data()+2),(w.size()-2)*sizeof(uint32_t)) ||
            !quartzPreset(w,preset) || preset.entry>=lib->entries().size()) return 1;
        const auto &name=lib->entries()[preset.entry].name;
        air::ConstantAssignments values;
        for (size_t i=header;i<w.size()-trailer;i+=6)
            values.push_back({{},w[i],air::ConstantType(w[i+1]),w[i+2]});
        if (encode(*lib,name,Op::Graphics,values)!=w) return 1;
        const auto before=air::Library::threadCacheStats();
        auto shader=lib->lookupCachedControlledFragment(XMETAL_A840_CHIP_ID,name,values,{});
        const auto delta=air::Library::threadCacheStats()-before;
        if (!shader || delta.probes!=1 || delta.fallbackHits!=1 || delta.stores) return 1;
        ++count;
    }
    if (!count || input.bad() || std::to_string(count)!=argv[5] || !fs::is_empty(argv[4])) return 1;
    std::cout<<"PASS verified merged QuartzCore fallback hits="<<count<<" private stores=0\n";
    return 0;
}
