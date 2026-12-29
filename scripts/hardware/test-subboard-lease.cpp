// SPDX-License-Identifier: BSD-2-Clause-Patent
// c++ -std=c++17 -pthread -I../package -I../../UniXNU-sm8850-common/spmi test-subboard-lease.cpp
#include "InfinitiSubboardLease.h"
#include <atomic>
#include <cassert>
#include <cstdio>
#include <mutex>
#include <thread>

using namespace InfinitiSubboardLease;

static void checkProfile()
{
    char compat[] = "D94AP\0oneplus,infiniti\0qcom,sm8850\0qcom,canoe";
    const uint8_t buf[]{0, 1, 0, 0, 0};
    const auto *p = buf + 1;
    assert(matchesProfile(compat, sizeof(compat), p, 4, false));
    assert(!matchesProfile(compat, sizeof(compat), p, 4, true));
    assert(!matchesProfile(compat, sizeof(compat), buf, 4, false));
    assert(!matchesProfile(compat, sizeof(compat), nullptr, 4, false));
    assert(!matchesProfile(nullptr, sizeof(compat), p, 4, false));
    for (unsigned i = 0; i != sizeof(compat); ++i) {
        assert(!matchesProfile(compat, i, p, 4, false));
        compat[i] ^= 1;
        assert(!matchesProfile(compat, sizeof(compat), p, 4, false));
        compat[i] ^= 1;
    }
    for (unsigned bytes = 0; bytes != 8; ++bytes)
        if (bytes != 4) assert(!matchesProfile(compat, sizeof(compat), p, bytes, false));
    for (uint32_t sleep : {0u, 2u, 256u, UINT32_MAX})
        assert(!matchesProfile(compat, sizeof(compat), &sleep, 4, false));
}

struct HostMutex {
    std::mutex lock;
    std::atomic<bool> shutdown{false};
    bool shuttingDown() const { return shutdown; }
    bool tryEnter() { return lock.try_lock(); }
    void enter() { lock.lock(); }
    void leave() { lock.unlock(); }
};

static void checkShutdown()
{
    Reservation<HostMutex> gate{};
    gate.mutex.shutdown = true;
    assert(!gate.begin() && !gate.active);
    gate.mutex.shutdown = false;
    assert(gate.begin() && gate.active);
    gate.finish(true);
    assert(!gate.available() && !gate.active && !gate.begin());
}

static void checkDrain()
{
    Reservation<HostMutex> gate{};
    std::atomic<bool> done{false};
    assert(gate.begin());
    std::thread pm([&] {
        assert(!gate.begin());
        gate.drain();
        assert(!gate.active && !gate.begin());
        done = true;
    });
    while (gate.available()) std::this_thread::yield();
    assert(!done && gate.active);
    gate.finish(false);
    pm.join();
    assert(done && !gate.begin());
}

static void checkExclusive()
{
    Reservation<HostMutex> gate{};
    std::atomic<unsigned> owners{0}, completed{0};
    std::thread workers[4];
    for (auto &worker : workers) worker = std::thread([&] {
        for (unsigned i = 0; i != 5000; ++i) {
            while (!gate.begin()) std::this_thread::yield();
            assert(owners++ == 0 && gate.active);
            ++completed;
            assert(owners-- == 1);
            gate.finish(false);
        }
    });
    for (auto &worker : workers) worker.join();
    assert(completed == 20000 && !owners && !gate.active);
}

int main()
{
    checkProfile();
    checkShutdown();
    checkDrain();
    checkExclusive();
    puts("PASS PLK110 exact ADT, sleep override refusal, shutdown, quarantine, PM drain and 20000 exclusive reservations");
}
