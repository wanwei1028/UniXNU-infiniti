// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "Wave1.hpp"
#include "BootSession.hpp"
#include <IOKit/IOKitLib.h>
#include <mach/mach.h>
#include <algorithm>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>
#include <string>

#ifdef XMETAL_WAVE2
int runRenderChecks(NSString *, FILE *, NSString *, FILE *);
#endif

static bool ready()
{
    for (unsigned i = 0; i < 120; ++i) {
        auto service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("NativeAdrenoGpuPublished"));
        if (service) {
            IOObjectRelease(service);
            return true;
        }
        sleep(1);
    }
    return false;
}

static int measure(const char *name, bool online, FILE *csv, Wave1Trace trace)
{
    if (!online) {
        std::fputs("NativeAdrenoGpuPublished timeout (120s)\n", stderr);
        return 3;
    }
    if (!std::strcmp(name, "fifo")) return fifo(csv, trace);
    bool stock = !std::strcmp(name, "quartzcore");
    const char *args[] = {"xMetal-wave1-diag", stock ? "--verify-system-modes" : "--verify-modes",
                          stock ? "/System/Library/Frameworks/QuartzCore.framework/default.metallib"
                                : "/usr/libexec/gradients.metallib"};
    return runWave1(3, args, csv, trace);
}

static bool finish(FILE *fp)
{
    bool ok = !std::ferror(fp);
    return std::fclose(fp) == 0 && ok;
}

static bool publish(const std::string &path, const std::string &text, int dest = AT_FDCWD)
{
    auto tmp = path + ".tmp";
    auto fp = std::fopen(tmp.c_str(), "wx");
    if (!fp) return false;
    std::fprintf(fp, "%s\n", text.c_str());
    return finish(fp) && !renameat(AT_FDCWD, tmp.c_str(), dest, path.c_str());
}

struct Memory {
    uint64_t peak = 0;
    bool failed = false;

    void sample(FILE *fp, unsigned round, const char *suite, xMetalDevice *device,
                const char *mode, const char *scene, const char *stage, uint64_t fence)
    {
        auto t = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
        task_vm_info_data_t vm{};
        mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
        auto kr = task_info(mach_task_self(), TASK_VM_INFO, reinterpret_cast<task_info_t>(&vm), &count);
        if (kr != KERN_SUCCESS || count < TASK_VM_INFO_REV1_COUNT || !vm.phys_footprint) {
            if (!failed) std::fprintf(stderr, "TASK_VM_INFO failed: %d, count %u\n", kr, count);
            failed = true;
        }
        if (count >= TASK_VM_INFO_REV3_COUNT && vm.ledger_phys_footprint_peak > 0)
            peak = std::max(peak, uint64_t(vm.ledger_phys_footprint_peak));
        peak = std::max(peak, uint64_t(vm.phys_footprint));
        std::fprintf(fp, "%u,%s,%s,%s,%s,%llu,%llu,%llu,%lu,%llu,%llu\n",
                     round, suite, mode, scene, stage, t, uint64_t(vm.phys_footprint), peak,
                     (unsigned long)device.currentAllocatedSize, fence, uint64_t(vm.limit_bytes_remaining));
    }
};

static int run()
{
    umask(0022);
    for (unsigned i = 0; chdir("/private/var/mobile/Media") != 0; ++i) {
        if (i == 90) return 10;
        sleep(1);
    }
    if (mkdir("xMetalWave1", 0755) && errno != EEXIST) return 10;
    int dir = open("xMetalWave1", O_DIRECTORY | O_RDONLY | O_NOFOLLOW);
    if (dir < 0 || fchdir(dir) || fchmod(dir, 0755)) return 10;
    if (unlink("DONE") && errno != ENOENT) return 10;
    std::string token = NSUUID.UUID.UUIDString.UTF8String;
    if (mkdir(token.c_str(), 0755) || chdir(token.c_str())) return 10;
    if (!publish("boot-session", bootSession().UTF8String ?: "")) return 10;
    auto log = std::fopen("wave1.log", "wx");
    auto progress = std::fopen("progress.csv", "wx");
    if (!log || !progress || std::setvbuf(log, nullptr, _IOLBF, 0) ||
        std::setvbuf(progress, nullptr, _IOLBF, 0)) return 10;
    std::fprintf(log, "run %s\n", token.c_str());
    std::fputs("round,suite,mode,scene,stage,monotonic_ns,footprint_bytes,peak_bytes,"
               "allocated_bytes,fence,limit_bytes_remaining\n", progress);
    if (!publish("CURRENT", token, dir)) return 10;
    bool online = ready();
    std::fprintf(log, "NativeAdrenoGpuPublished %s\n", online ? "ready" : "timeout");
    __block Memory memory;
    int result = 0;
    for (unsigned round = 1; round <= 3; ++round) {
        auto path = "round" + std::to_string(round);
        if (mkdir(path.c_str(), 0755)) return 10;
        for (auto name : {"fixture", "quartzcore", "fifo"}) @autoreleasepool {
            alarm(120);
            std::fprintf(log, "round %u %s start\n", round, name);
            auto base = path + "/" + name;
            if (!std::freopen((base + ".stdout").c_str(), "wx", stdout) ||
                !std::freopen((base + ".stderr").c_str(), "wx", stderr) ||
                std::setvbuf(stdout, nullptr, _IOLBF, 0) || std::setvbuf(stderr, nullptr, _IONBF, 0)) return 10;
            auto csv = std::fopen((base + ".csv").c_str(), "wx");
            if (!csv || std::setvbuf(csv, nullptr, _IOLBF, 0)) return 10;
            uint64_t start = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
            int status = measure(name, online, csv, ^(xMetalDevice *d, const char *mode, const char *scene,
                                                       const char *stage, uint64_t fence) {
                memory.sample(progress, round, name, d, mode, scene, stage, fence);
            });
            std::fprintf(log, "round %u %s exit %d elapsed_ns %llu\n", round, name, status,
                         clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW) - start);
            if (!finish(csv) || std::fflush(stdout) || std::fflush(stderr) || std::ferror(stdout) ||
                std::ferror(stderr) || std::ferror(log) || std::ferror(progress)) return 10;
            if (!publish(base + ".exit-status", std::to_string(status))) return 10;
            if (status && !result) result = status;
        }
    }
    if (!finish(progress) || !finish(log)) return 10;
    if (memory.failed && !result) result = 10;
#ifdef XMETAL_WAVE2
    if (!result) @autoreleasepool {
        alarm(120);
        if (!std::freopen("render.stdout","wx",stdout) || !std::freopen("render.stderr","wx",stderr) ||
            std::setvbuf(stdout,nullptr,_IOLBF,0) || std::setvbuf(stderr,nullptr,_IONBF,0)) return 10;
        auto csv = std::fopen("render.csv","wx");
        auto frames = std::fopen("frames.csv","wx");
        if (!csv || !frames || std::setvbuf(csv,nullptr,_IOLBF,0)) return 10;
        result = runRenderChecks(@"/usr/libexec/gradients.metallib",csv,
                                  @"/System/Library/Frameworks/QuartzCore.framework/default.metallib",frames);
        if (!finish(frames) || !finish(csv) || std::fflush(stdout) || std::fflush(stderr) || std::ferror(stdout) ||
            std::ferror(stderr) || !publish("render.exit-status",std::to_string(result))) return 10;
    }
#endif
    if (!publish("DONE", token + " " + std::to_string(result), dir)) return 10;
    close(dir);
    return result;
}

int main()
{
    @autoreleasepool {
        alarm(360);
        return run();
    }
}
