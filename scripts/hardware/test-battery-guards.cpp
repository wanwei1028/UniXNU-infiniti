// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "InfinitiBatteryGuards.h"
#include <cassert>
#include <cstdio>

using namespace infiniti_odm;
int main()
{
    SubboardGuard sensor;
    BatteryGuards guards{};
    uint64_t now = 5000;
    auto sample = [&](int32_t bat) {
        return guards.update(Battery::encode(bat, now), sensor.load(), now);
    };
    assert(sample(3800).guardCentiC == 3800 && !guards.ntc.fresh);
    sensor.publish(4350, now * 1000, now);
    sensor.publish(INT32_MIN, 0, now); // dropped before first governor tick
    assert(sample(3800).guardCentiC == 4350 && !guards.ntc.fresh);
    sensor.publish(3500, (now - 1) * 1000, now);
    assert(sample(3700).guardCentiC == 4350 && !guards.ntc.fresh);
    sensor.publish(3500, (now + 1) * 1000, now);
    assert(sample(3700).guardCentiC == 4350 && !guards.ntc.fresh);
    ++now;
    sensor.publish(3900, now * 1000, now);
    assert(sample(4700).guardCentiC == 4700 && guards.ntc.fresh);
    now += Battery::maxAgeMs + 1;
    assert(sample(3800).guardCentiC == 3900 && !guards.ntc.fresh);
    sensor.publish(3600, (now - Battery::maxAgeMs - 1) * 1000, now);
    assert(sample(3800).guardCentiC == 3900 && !guards.ntc.fresh);
    ++now;
    sensor.publish(3500, now * 1000, now);
    assert(sample(4200).guardCentiC == 4200 && guards.ntc.fresh);
    assert(guards.update(Battery::lostLink, sensor.load(), now).guardCentiC == 4200);
    assert(sample(3500).fresh && guards.bat.fresh && guards.ntc.fresh);
    assert(guards.update(0, 0, now).guardCentiC == 3500);
    for (int32_t t = -2000; t <= 9000; ++t) {
        ++now;
        sensor.publish(t, now * 1000, now);
        const int32_t opposing = 7000 - t;
        const auto value = sample(opposing);
        assert(value.fresh && value.guardCentiC == (t > opposing ? t : opposing));
    }
    puts("PASS two independent thermal votes, loss, freshness, replay, 11001 paired temperatures");
}
