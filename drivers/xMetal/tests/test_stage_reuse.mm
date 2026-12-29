// SPDX-License-Identifier: BSD-2-Clause-Patent
// Arguments: Choices.metallib, fragment.metallib, fresh private stage-cache directory,
// optionally QuartzCore default.metallib.
#include "../NativePrograms.hpp"
#include <condition_variable>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <fstream>
#include <thread>

using namespace xmetal::driver;
namespace air = xmetal::air;
using namespace std::chrono_literals;

#define CHECK(ok) do { if (!(ok)) { std::fprintf(stderr, "%d: %s\n", __LINE__, #ok); std::abort(); } } while (false)

namespace {
std::unique_ptr<air::Library> load(const char *path)
{
    std::ifstream input(path, std::ios::binary);
    std::vector<uint8_t> bytes(std::istreambuf_iterator<char>{input}, {});
    std::string error;
    auto catalog = air::Library::open(bytes.data(), bytes.size(), error);
    if (!catalog) std::fprintf(stderr, "fixture open: %s\n", error.c_str());
    CHECK(catalog && error.empty());
    return catalog;
}

struct Gate {
    std::mutex lock;
    std::condition_variable cv;
    unsigned arrived = 0;

    bool arrive(unsigned target, std::chrono::milliseconds timeout)
    {
        std::unique_lock<std::mutex> guard(lock);
        if (++arrived == target) cv.notify_all();
        return cv.wait_for(guard, timeout, [&] { return arrived >= target; });
    }
};

void checkSameKey(const air::Library &catalog, const std::string &name,
                  const air::ConstantAssignments &values, air::Stage stage)
{
    constexpr unsigned requests = 8;
    FunctionSpecializations cache;
    Gate start, overlap;
    std::array<std::thread, requests> threads;
    std::array<NativeBuildTiming, requests> samples{};
    std::atomic<unsigned> builds{0};
    std::atomic<int64_t> loweringNs{0};
    for (unsigned i = 0; i < requests; ++i) threads[i] = std::thread([&, i] {
        CHECK(start.arrive(requests, 2s));
        air::SpecializedFunction result;
        std::string error;
        CHECK(cache.get(name, values, result, &error, [&](auto &out, auto &why) {
            ++builds;
            // Keep the first real lowering in flight while peers reach the cache.
            overlap.arrive(requests, 40ms);
            const auto begin = NativeBuildTiming::Clock::now();
            const bool ok = catalog.specialize(name, values, out, why);
            loweringNs += std::chrono::duration_cast<std::chrono::nanoseconds>(
                NativeBuildTiming::Clock::now() - begin).count();
            return ok;
        }, &samples[i]));
        CHECK(error.empty() && result.signature.stage == stage &&
              result.bindings.size() == values.size() && result.bindings[0].bits == values[0].bits);
    });
    for (auto &thread : threads) thread.join();
    unsigned timedRuns = 0, joined = 0;
    for (const auto &sample : samples) {
        timedRuns += sample.ran;
        joined += !sample.ran && sample.wait >= 1ms;
    }
    std::printf("%u concurrent identical requests: %u actual frontend invocations, %u waited/reused, %lld ns aggregate lowering wall time\n",
                requests, builds.load(), joined, (long long)loweringNs.load());
    std::fflush(stdout);
    CHECK(builds == 1 && timedRuns == 1);

    air::SpecializedFunction out;
    std::string error;
    NativeBuildTiming warm;
    CHECK(cache.get(name, values, out, &error, [](auto &, auto &) { std::abort(); return false; }, &warm));
    CHECK(!warm.ran && !warm.wait.count() && !warm.work.count());
}

void checkDistinct(const air::Library &catalog)
{
    const std::string name = "strongGear";
    FunctionSpecializations cache;
    Gate both;
    std::array<std::thread, 2> threads;
    for (unsigned i = 0; i < threads.size(); ++i) threads[i] = std::thread([&, i] {
        const air::ConstantAssignments values{{{}, 2, air::ConstantType::UInt, i + 17}};
        air::SpecializedFunction result;
        std::string error;
        CHECK(cache.get(name, values, result, &error, [&](auto &out, auto &why) {
            CHECK(both.arrive(2, 2s));
            return catalog.specialize(name, values, out, why);
        }));
        CHECK(error.empty() && result.bindings.size() == 1 && result.bindings[0].bits == i + 17);
    });
    for (auto &thread : threads) thread.join();

    auto get = [&](const char *rawName, bool ok) {
        const air::ConstantAssignments values{{rawName, UINT32_MAX, air::ConstantType::UInt, 17}};
        air::SpecializedFunction out;
        std::string error;
        NativeBuildTiming timing;
        CHECK(cache.get(name, values, out, &error, [&](auto &result, auto &why) {
            return catalog.specialize(name, values, result, why);
        }, &timing) == ok);
        CHECK(timing.ran && error.empty() == ok);
        if (ok) CHECK(out.bindings.size() == 1 && out.bindings[0].index == 2);
    };
    get("offsetWord", true);
    get("missingName", false);
    get("missingName", false);
    std::puts("PASS distinct same-symbol bindings run independently, raw names validate, failures retry");
}

void checkRecovery(const air::Library &catalog, bool raise)
{
    struct Injected {};
    const std::string name = "strongGear";
    const air::ConstantAssignments values{{{}, 2, air::ConstantType::UInt, 21}};
    FunctionSpecializations cache;
    Gate entered, hold;
    std::thread first([&] {
        air::SpecializedFunction out;
        std::string error;
        try {
            CHECK(!cache.get(name, values, out, &error, [&](auto &, std::string &why) {
                CHECK(entered.arrive(2, 2s));
                CHECK(!hold.arrive(2, 20ms));
                if (raise) throw Injected{};
                why = "transient test failure";
                return false;
            }));
            CHECK(!raise && error == "transient test failure");
        } catch (const Injected &) {
            CHECK(raise);
        }
    });
    CHECK(entered.arrive(2, 2s));
    air::SpecializedFunction out;
    std::string error;
    NativeBuildTiming timing;
    CHECK(cache.get(name, values, out, &error, [&](auto &result, auto &why) {
        return catalog.specialize(name, values, result, why);
    }, &timing));
    first.join();
    CHECK(timing.ran && error.empty() && out.bindings.size() == 1 && out.bindings[0].bits == 21);
    CHECK(cache.get(name, values, out, &error, [](auto &, auto &) { std::abort(); return false; }));
    std::printf("PASS %s recovery: following caller retried after %lld us same-key wait\n",
                raise ? "exception" : "failure", (long long)timing.wait.count());
}

void checkStages(air::Library &catalog, const char *cacheDir, const std::string &name,
                 const air::ConstantAssignments &values)
{
    CHECK(catalog.enableGraphicsCache(cacheDir, {}));
    NativePrograms programs;
    NativeBuildTiming timing;
    unsigned compilerCalls = 0;
    auto stage = [&] {
        return programs.getDirectGraphics(air::Stage::Fragment, name, [&](ProgramSet &built) {
            ++compilerCalls;
            std::string error;
            built.primary = catalog.compileGraphics(XMETAL_A840_CHIP_ID, name, air::Stage::Fragment, values, error);
            if (!built.primary) std::fprintf(stderr, "fixture compile: %s\n", error.c_str());
            CHECK(built.primary && error.empty());
            return true;
        }, false, &timing);
    };
    auto fresh = stage();
    CHECK(fresh && timing.ran && !timing.wait.count() && catalog.graphicsCacheHits() == 0 && compilerCalls == 1);
    const auto coldUs = timing.work.count();
    const auto &binary = fresh->primary->binary();
    CHECK(binary.code_bytes);
    const auto *bytes = reinterpret_cast<const uint8_t *>(binary.code);
    std::vector<uint8_t> code(bytes, bytes + binary.code_bytes);
    CHECK(stage() == fresh && !timing.ran && !timing.work.count() && catalog.graphicsCacheHits() == 0 && compilerCalls == 1);
    std::weak_ptr<const ProgramSet> weak = fresh;
    fresh.reset();
    CHECK(weak.expired());
    auto restored = stage();
    CHECK(restored && timing.ran && catalog.graphicsCacheHits() == 1 && compilerCalls == 2);
    const auto &hit = restored->primary->binary();
    CHECK(hit.code_bytes == code.size() && !std::memcmp(hit.code, code.data(), code.size()));
    std::printf("PASS cold compiler %lld us, weak live reuse, actual disk restore %lld us; identical IR3 bytes\n",
                (long long)coldUs, (long long)timing.work.count());
}

void checkQuartz(const char *fixture, const char *cacheDir)
{
    auto catalog = load(fixture);
    const std::string name = "fixed_frag_lph_cph";
    air::FunctionInfo info;
    std::string error;
    CHECK(catalog->reflect(name, info, error) && info.stage == air::Stage::Fragment);
    air::ConstantAssignments request;
    for (const auto &c : info.constants) {
        uint32_t bits = 0;
        switch (c.index) {
        case 5: case 7: case 15: case 32: case 51: case 53: bits = 1; break;
        case 28: bits = 0x44; break;
        case 29: bits = 63; break;
        }
        request.push_back({{}, c.index, c.type, bits});
    }
    std::puts("QuartzCore fixture:");
    checkSameKey(*catalog, name, request, air::Stage::Fragment);
    air::SpecializedFunction result;
    CHECK(catalog->specialize(name, request, result, error));
    checkStages(*catalog, cacheDir, name, result.bindings);
}
}

int main(int argc, char **argv)
{
    CHECK(argc == 4 || argc == 5);
    auto catalog = load(argv[1]);
    checkSameKey(*catalog, "strongGear", {{{}, 2, air::ConstantType::UInt, 19}}, air::Stage::Kernel);
    checkDistinct(*catalog);
    checkRecovery(*catalog, false);
    checkRecovery(*catalog, true);
    checkStages(*load(argv[2]), argv[3], "texelAtPixel", {});
    if (argc == 5) checkQuartz(argv[4], argv[3]);
}
