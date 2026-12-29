// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "xMetalAir.hpp"
#include "xMetalBinning.h"
#include "air2nir/StageCache.hpp"
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fcntl.h>
#include <filesystem>
#include <fstream>
#include <iterator>
#include <sys/stat.h>
#include <thread>
#include <unistd.h>

using namespace xmetal::air;
#define CHECK(x) do { if (!(x)) { std::fprintf(stderr, "%d: %s\n", __LINE__, #x); std::abort(); } } while (0)

static constexpr uint32_t chip = XMETAL_A840_CHIP_ID;
using Key = std::vector<v2::ControlByte>;

static std::unique_ptr<Shader> fragment(const Library &lib, const Key &key, Key &mask)
{
    std::string error;
    auto f = lib.compileControlledFragment(chip, "controlled", {}, key, mask, error);
    CHECK(f && error.empty() && mask.size() == 8);
    for (size_t i = 0; i < mask.size(); ++i)
        CHECK(mask[i].index == (i < 4 ? 7 : 30) && mask[i].offset == (i < 4 ? i + 4 : i - 4) &&
              mask[i].value == (key.empty() ? 0 : key[i].value));
    return f;
}

static void match(const Shader &s, const Shader &ref)
{
    const auto &a = s.binary(), &b = ref.binary();
    CHECK(a.code_bytes && a.code_bytes == b.code_bytes && !std::memcmp(a.code, b.code, a.code_bytes));
    CHECK(a.uniform_range_count == b.uniform_range_count &&
          !std::memcmp(a.uniform_ranges, b.uniform_ranges, a.uniform_range_count * sizeof(xMetalUniformRange)));
    const auto &la = s.interpolated(), &lb = ref.interpolated();
    CHECK(la.buffers.size() == lb.buffers.size() && la.varyings.size() == lb.varyings.size());
    for (size_t i = 0; i < la.buffers.size(); ++i)
        CHECK(la.buffers[i].index == lb.buffers[i].index && la.buffers[i].bytes == lb.buffers[i].bytes &&
              la.buffers[i].alignment == lb.buffers[i].alignment);
    for (size_t i = 0; i < la.varyings.size(); ++i)
        CHECK(la.varyings[i].key == lb.varyings[i].key && la.varyings[i].lanes == lb.varyings[i].lanes &&
              la.varyings[i].half == lb.varyings[i].half);
}

int main(int argc, char **argv)
{
    CHECK(argc == 4);
    std::ifstream input(argv[1], std::ios::binary);
    std::vector<uint8_t> bytes(std::istreambuf_iterator<char>{input}, {});
    std::string error;
    auto lib = Library::open(bytes.data(), bytes.size(), error);
    auto fresh = Library::open(bytes.data(), bytes.size(), error);
    CHECK(lib && fresh);
    if (!std::strcmp(argv[3], "reject")) {
        CHECK(!lib->enableGraphicsCache(argv[2]));
        return 0;
    }
    CHECK(lib->enableGraphicsCache(argv[2]) && !lib->enableGraphicsCache(argv[2]));
    if (!std::strcmp(argv[3], "wide")) {
        CHECK(fresh->enableGraphicsCache(argv[2]));
        for (const auto name : {"airPacked", "airTwelve", "airSixteen"}) {
            const auto stage = !std::strcmp(name, "airPacked") ? Stage::Vertex : Stage::Fragment;
            auto a = lib->compileGraphics(chip, name, stage, {}, error);
            auto b = fresh->compileGraphics(chip, name, stage, {}, error);
            CHECK(a && b);
            match(*a, *b);
            const auto &l = b->interpolated();
            if (stage == Stage::Vertex) {
                CHECK(l.vertexStreams.size() == 2 && l.vertexStreams[0].offset == 0 &&
                      l.vertexStreams[1].index == 7 && l.vertexStreams[1].stride == 20 &&
                      l.vertexStreams[1].offset == 16);
            } else if (l.sampled()) {
                CHECK(l.sampleCount() == 16 && l.sample(15).textureIndex == 31 && l.sample(15).samplerIndex == 15);
            } else {
                CHECK(l.buffers.size() == 12 && l.buffers[11].index == 30 && b->binary().uniform_bytes[11] == 4);
            }
        }
        CHECK(!lib->graphicsCacheHits() && fresh->graphicsCacheHits() == 3);
        std::puts("PASS 3/3 cached packed vertex, 12 uniforms and 16 texture pairs");
        return 0;
    }
    auto vs = [&](Library &source) {
        auto v = source.compileGraphics(chip, "panel", Stage::Vertex, {}, error);
        CHECK(v && error.empty());
        return v;
    };
    if (!std::strcmp(argv[3], "collision")) {
        StageCache cache;
        cache.dir = open(argv[2], O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        CHECK(cache.dir >= 0);
        std::array<StageCache::Digest, 9> keys{};
        for (unsigned i = 0; i < keys.size(); ++i) keys[i] = {4, 0xc7, uint8_t(i)};
        std::thread writers[8];
        std::atomic<unsigned> ready{0};
        for (unsigned i = 0; i < 8; ++i)
            writers[i] = std::thread([&, i, v = vs(*fresh)] {
                ++ready;
                while (ready != 8) std::this_thread::yield();
                cache.write(keys[i], *v, nullptr);
            });
        for (auto &writer : writers) writer.join();
        auto ref = vs(*fresh);
        auto count = [&] {
            unsigned n = 0;
            for (auto &k : keys) {
                auto hit = cache.read(k, Stage::Vertex, nullptr);
                if (hit) { match(*hit, *ref); ++n; }
            }
            return n;
        };
        CHECK(count() == 8 && !cache.read(keys[8], Stage::Vertex, nullptr));
        CHECK(!cache.read(keys[0], Stage::Fragment, nullptr));
        int fd = openat(cache.dir, "4c7.stage", O_RDWR | O_CLOEXEC);
        uint8_t b;
        CHECK(fd >= 0 && pread(fd, &b, 1, 64) == 1);
        b ^= 1;
        CHECK(pwrite(fd, &b, 1, 64) == 1 && close(fd) == 0);
        CHECK(count() == 7);
        for (unsigned i = 0; i < 8; ++i)
            if (!cache.read(keys[i], Stage::Vertex, nullptr)) cache.write(keys[i], *ref, nullptr);
        CHECK(count() == 8);
        cache.write(keys[8], *ref, nullptr);
        CHECK(count() == 8 && cache.read(keys[8], Stage::Vertex, nullptr));
        std::puts("PASS 8 colliding concurrent writers, payload repair, bounded ninth-key eviction");
        return 0;
    }
    using Clock = std::chrono::steady_clock;
    auto start = Clock::now();
    auto v = vs(*lib);
    Key mask;
    auto generic = fragment(*lib, {}, mask);
    std::unique_ptr<Shader> variants[4];
    for (unsigned i = 0; i < 4; ++i) {
        Key key = mask, folded;
        key[0].value = i & 1;
        key[4].value = i >> 1;
        variants[i] = fragment(*lib, key, folded);
    }
    const auto us = std::chrono::duration_cast<std::chrono::microseconds>(Clock::now() - start).count();
    std::printf("Graphics cache %llu/6 hits, %lld us\n", lib->graphicsCacheHits(), (long long)us);
    std::fflush(stdout);
    CHECK(lib->graphicsCacheHits() == std::strtoul(argv[3], nullptr, 10));
    auto ref = vs(*fresh);
    match(*v, *ref);
    Key ignored;
    match(*generic, *fragment(*fresh, {}, ignored));
    xMetalBinningView a{}, b{};
    CHECK(xmetal_binary_binning(&v->binary(), &a, nullptr, 0));
    CHECK(xmetal_binary_binning(&ref->binary(), &b, nullptr, 0));
    CHECK(a.code_bytes == b.code_bytes && !std::memcmp(a.code, b.code, a.code_bytes));
    for (unsigned i = 0; i < 4; ++i) {
        Key key = mask;
        key[0].value = i & 1;
        key[4].value = i >> 1;
        match(*variants[i], *fragment(*fresh, key, ignored));
        CHECK(variants[i]->interpolated().buffers.at(0).index == (i < 2 ? 19u : 7u));
        xMetalLinkage l{};
        CHECK(v->connects(*variants[i]) &&
              xmetal_binary_link(&v->binary(), &variants[i]->binary(), &l, nullptr, 0));
    }
    auto hits = lib->graphicsCacheHits();
    auto plain = lib->compileGraphics(chip, "controlled", Stage::Fragment, {}, error);
    CHECK(plain && lib->graphicsCacheHits() == hits + 1);
    match(*plain, *generic);
    hits = lib->graphicsCacheHits();
    for (unsigned i = 0; i < 4; ++i) {
        Key key = mask;
        key[0].value = i & 1;
        key[4].value = i >> 1;
        auto fast = lib->lookupCachedControlledFragment(chip, "controlled", {}, key, nullptr);
        CHECK(fast);
        match(*fast, *variants[i]);
    }
    CHECK(lib->graphicsCacheHits() == hits + 4);
    {
        Key missKey = mask;
        missKey[0].value = 0xfe;
        CHECK(!lib->lookupCachedControlledFragment(chip, "controlled", {}, missKey, nullptr));
    }
    hits = lib->graphicsCacheHits();
    mask.pop_back();
    CHECK(!lib->compileControlledFragment(chip, "controlled", {}, mask, ignored, error) && ignored.empty());
    CHECK(!lib->compileGraphics(0, "panel", Stage::Vertex, {}, error));
    CHECK(!lib->compileGraphics(chip, "panel", Stage::Fragment, {}, error));
    CHECK(lib->graphicsCacheHits() == hits);
    std::thread readers[8];
    for (auto &reader : readers) reader = std::thread([&] {
        Key controls;
        match(*fragment(*lib, {}, controls), *generic);
    });
    for (auto &reader : readers) reader.join();
    CHECK(lib->graphicsCacheHits() == hits + 8);
    {
        // Private cache dir with 0755/0750 owned by euid must be tightened to 0700 and stay writable;
        // group/world-writable 0777 must still be rejected.
        char permTmpl[] = "/tmp/xmetal-stage-perm-XXXXXX";
        char *permDir = mkdtemp(permTmpl);
        CHECK(permDir && chmod(permDir, 0755) == 0);
        auto permWriter = Library::open(bytes.data(), bytes.size(), error);
        CHECK(permWriter && permWriter->enableGraphicsCache(permDir, {}));
        struct stat st{};
        CHECK(stat(permDir, &st) == 0 && (st.st_mode & 0077) == 0);
        auto permShader = permWriter->compileGraphics(chip, "panel", Stage::Vertex, {}, error);
        CHECK(permShader && error.empty() && permWriter->graphicsCacheHits() == 0);
        auto permReader = Library::open(bytes.data(), bytes.size(), error);
        CHECK(permReader && permReader->enableGraphicsCache(permDir, {}));
        auto permHit = permReader->compileGraphics(chip, "panel", Stage::Vertex, {}, error);
        CHECK(permHit && permReader->graphicsCacheHits() == 1);
        match(*permHit, *permShader);
        CHECK(chmod(permDir, 0777) == 0);
        auto permBad = Library::open(bytes.data(), bytes.size(), error);
        CHECK(permBad && !permBad->enableGraphicsCache(permDir, {}));
        (void)chmod(permDir, 0700);
        std::error_code ec;
        std::filesystem::remove_all(permDir, ec);
    }
    {
        // compileGraphics must not poison compileControlledFragment with an empty mask,
        // and once analyzed both paths share the unified cache key.
        char ctrlTmpl[] = "/tmp/xmetal-stage-ctrl-XXXXXX";
        char *ctrlDir = mkdtemp(ctrlTmpl);
        CHECK(ctrlDir);
        auto plainCold = Library::open(bytes.data(), bytes.size(), error);
        CHECK(plainCold && plainCold->enableGraphicsCache(ctrlDir, {}));
        auto p0 = plainCold->compileGraphics(chip, "controlled", Stage::Fragment, {}, error);
        CHECK(p0 && error.empty() && plainCold->graphicsCacheHits() == 0);
        auto plainWarm = Library::open(bytes.data(), bytes.size(), error);
        CHECK(plainWarm && plainWarm->enableGraphicsCache(ctrlDir, {}));
        auto p1 = plainWarm->compileGraphics(chip, "controlled", Stage::Fragment, {}, error);
        CHECK(p1 && error.empty() && plainWarm->graphicsCacheHits() == 1);
        match(*p1, *p0);
        auto ctrlUpgrade = Library::open(bytes.data(), bytes.size(), error);
        CHECK(ctrlUpgrade && ctrlUpgrade->enableGraphicsCache(ctrlDir, {}));
        Key upgradedMask;
        auto c0 = fragment(*ctrlUpgrade, {}, upgradedMask);
        CHECK(ctrlUpgrade->graphicsCacheHits() == 0 && upgradedMask.size() == 8);
        match(*c0, *p0);
        auto ctrlWarm = Library::open(bytes.data(), bytes.size(), error);
        CHECK(ctrlWarm && ctrlWarm->enableGraphicsCache(ctrlDir, {}));
        Key warmMask;
        auto c1 = fragment(*ctrlWarm, {}, warmMask);
        CHECK(ctrlWarm->graphicsCacheHits() == 1 && warmMask.size() == 8);
        match(*c1, *c0);
        auto unifiedPlain = ctrlWarm->compileGraphics(chip, "controlled", Stage::Fragment, {}, error);
        CHECK(unifiedPlain && error.empty() && ctrlWarm->graphicsCacheHits() == 2);
        match(*unifiedPlain, *c0);
        std::error_code ec;
        std::filesystem::remove_all(ctrlDir, ec);
    }
    std::puts("PASS byte-identical ISA, binning, linkage, masks, uniform slots, 8 concurrent readers, unified control key + sync cache lookup");
}
