// SPDX-License-Identifier: BSD-2-Clause-Patent
// c++ -std=c++17 -Wall -Wextra -Werror -O1 -fsanitize=address,undefined scripts/test-infiniti-gpu-busy.cpp
#include "InfinitiGpuBusy.h"
#include <cassert>
#include <cstdio>
#include <random>
using namespace infiniti_gpu_busy;

constexpr Sample point(uint64_t t, uint32_t busy, uint64_t gen=1)
{
    return {gen,t,t,busy,true};
}

int main()
{
    static_assert(configured(0xff000000, 0x10203020, 1));
    static_assert(!configured(0xffff0000, 0x20, 1));
    static_assert(!configured(0xff000000, 0x21, 1));
    static_assert(!configured(0xff000000, 0x20, 0));
    static_assert(!configured(0xff000000, 0x20, 3));
    constexpr Sample zero = point(0,0);
    static_assert(measure({},zero).status == Status::Unavailable);
    static_assert(measure(zero,{}).status == Status::Unavailable);
    static_assert(measure(point(1,0,0),point(2,1,0)).status == Status::Generation);
    static_assert(measure(point(1,5),point(200,7,2)).status == Status::Generation);
    static_assert(measure(point(1,0),point(1,0)).status == Status::Clock);
    static_assert(measure(point(10,0),point(8,0)).status == Status::Clock);
    static_assert(measure({1,2,1,0,true},point(10,0)).status == Status::Clock);
    static_assert(measure(zero,{1,3,2,0,true}).status == Status::Clock);
    static_assert(measure({1,1,5,0,true},{1,4,6,1,true}).status == Status::Clock);
    static_assert(measure(zero,point(modulus,0)).status == Status::WrapAmbiguous);
    static_assert(measure(zero,point(2*modulus,1)).status == Status::WrapAmbiguous);
    static_assert(measure(zero,{1,modulus-1,modulus,0,true}).status == Status::WrapAmbiguous);
    static_assert(measure(zero,point(100,101)).status == Status::ImpossibleBusy);
    static_assert(measure(point(10,10000),point(xoHz,0)).status == Status::ImpossibleBusy);
    static_assert(measure(point(1,UINT32_MAX),point(2,0)).busyTicks == 1);
    static_assert(measure(point(1,UINT32_MAX-7),point(11,2)).busyTicks == 10);
    static_assert(measure(point(0,0),point(20,20)).busyUs == 1);
    constexpr auto x = measure(zero,point(xoHz,xoHz/4));
    static_assert(x.status==Status::Ok && x.busyTicks==4800000 && x.busyUs==250000);
    static_assert(x.minBasisPoints==2500 && x.maxBasisPoints==2500);
    constexpr auto idle = measure(zero,point(xoHz,0));
    static_assert(idle.status==Status::Ok && !idle.busyTicks && !idle.maxBasisPoints);
    constexpr auto full = measure(zero,point(modulus-1,UINT32_MAX));
    static_assert(full.status==Status::Ok && full.busyUs==223696213);
    static_assert(full.minBasisPoints==10000 && full.maxBasisPoints==10000);
    constexpr auto jitter = measure({1,1,5,0,true},{1,98,104,101,true});
    static_assert(jitter.status==Status::Ok && jitter.elapsedMin==93 && jitter.elapsedMax==103);
    static_assert(jitter.minBasisPoints==9805 && jitter.maxBasisPoints==10000);
    static_assert(measure(point(UINT64_MAX-100,0),point(UINT64_MAX,100)).busyTicks==100);
    static_assert(measure(point(UINT64_MAX,1),point(0,2)).status==Status::Clock);
    std::mt19937_64 rand(79);
    for (unsigned i=0;i<200000;++i) {
        uint64_t gap=2048+rand()%(modulus-4096);
        uint64_t one=10000+rand()%1000000, two=one+gap;
        uint32_t value=uint32_t(rand()), active=uint32_t(rand()%(gap+1));
        Sample a{7,one-rand()%512,one+rand()%512,value,true};
        Sample b{7,two-rand()%512,two+rand()%512,uint32_t(value+active),true};
        auto result=measure(a,b);
        assert(result.status==Status::Ok && result.busyTicks==active);
        assert(result.elapsedMin<=gap && gap<=result.elapsedMax);
        assert(uint64_t(result.minBasisPoints)*gap<=10000ULL*active);
        assert(uint64_t(result.maxBasisPoints)*gap>=10000ULL*active);
        assert(result.maxBasisPoints<=10000);
        assert(result.busyUs==uint64_t(active)*1000000/xoHz);
    }
    std::puts("PASS: 200000 bounded intervals, zero, wrap, reset, overlap, quantization, configuration and stale timestamps");
}
