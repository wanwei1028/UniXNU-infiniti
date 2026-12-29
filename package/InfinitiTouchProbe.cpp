// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "InfinitiHidInput.h"
#include "InfinitiRpmh.h"
#include "wifi/InfinitiGccArbiter.h"
#include <IOKit/IODeviceMemory.h>
#include <IOKit/IOLib.h>
#include <kern/clock.h>
#include <kern/sched.h>
#include <kern/sched_prim.h>
#include <kern/thread.h>
#include <pexpert/pexpert.h>

static_assert(BASEPRI_PREEMPT == 92);

extern "C" {
#include "GeniSpi.h"
bool native_infiniti_log_enabled(void);
void native_infiniti_log_stage(const char *);
void native_infiniti_start_hid();
void native_infiniti_note_touch_activity(void);
void native_infiniti_gpu_note_touch_activity(void);
bool native_infiniti_display_is_sleeping(void);
IOReturn armcpu_spi_share(uint32_t intid, void (*handler)(void *), void *context) __attribute__((weak_import));
IOReturn armcpu_spi_mask(uint32_t intid, bool masked) __attribute__((weak_import));
kern_return_t kernel_thread_start_priority(thread_continue_t, void *, integer_t, thread_t *);
void thread_terminate_self(void) __attribute__((noreturn));
uint32_t native_touch_seq, native_touch_count;
uint32_t native_touch_xs[10], native_touch_ys[10], native_touch_ids[10];
}

namespace {
constexpr uint32_t clockOff = 1U << 31, branchVote = 1U << 26;
constexpr unsigned gpioIrq = 0x2004, gpioIrqIntrCfg = 0x2008, gpioIrqIntrStatus = 0x200c, gpioReset = 0x3000;
constexpr uint32_t kTouchTlmmIntid = 240U;
constexpr unsigned spiDelayCounters = 0x278;
constexpr unsigned maxContacts = 10, maxPayload = 256;
constexpr unsigned maxX = 20352, maxY = 44352;
constexpr uint8_t marker = 0xa5, padding = 0x5a;
constexpr uint8_t statusOK = 1, statusContinued = 3, identify = 0x10, touchReport = 0x11;
constexpr uint8_t reportConfig[] = {1, 6, 4, 7, 4, 8, 16, 9, 16, 3, 0};
bool probeArmed;
InfinitiTouchSinkFn touchSink;
InfinitiTouchTraceSinkFn touchTraceSink;
void (*buttonsSink)(unsigned);

bool bootFlag(const char *name)
{
    unsigned value = 0;
    return PE_parse_boot_argn(name, &value, sizeof(value)) && value == 1;
}

IOMemoryMap *mapRegisters(uint64_t base, bool write = false, unsigned size = 0x4000)
{
    auto *memory = IODeviceMemory::withRange(base, size);
    if (!memory) return nullptr;
    auto *map = memory->map(kIOMapInhibitCache | (write ? 0 : kIOMapReadOnly));
    memory->release();
    return map;
}

uint32_t readReg(void *ctx, uint32_t offset)
{
    auto *map = static_cast<IOMemoryMap *>(ctx);
    return *reinterpret_cast<volatile const uint32_t *>(map->getVirtualAddress() + offset);
}

void writeReg(void *ctx, uint32_t offset, uint32_t value)
{
    auto *map = static_cast<IOMemoryMap *>(ctx);
    *reinterpret_cast<volatile uint32_t *>(map->getVirtualAddress() + offset) = value;
    __asm__ volatile("dsb sy" ::: "memory");
}

void delay(void *, unsigned us) { IODelay(us); }

struct Packet {
    uint8_t head[4], payload[maxPayload];
    unsigned length;
};

unsigned le16(const uint8_t *p) { return p[0] | (unsigned(p[1]) << 8); }

struct SpmiPeripheral {
    IOMemoryMap *observer;
    IOMemoryMap *writer;
    unsigned apid, writerStride;

    bool byte(unsigned reg, uint8_t &value, bool write = false) const
    {
        auto *map = write ? writer : observer;
        if (!map || reg > 0xff) return false;
        const unsigned offset = apid * (write ? writerStride : 0x20);
        if (offset + 0x20 > map->getLength()) return false;
        if (write) writeReg(map, offset + 0x10, value);
        writeReg(map, offset, (write ? 0 : 1U << 27) | (reg << 4));
        for (unsigned i = 0; i < 1000; ++i) {
            const uint32_t status = readReg(map, offset + 8);
            if (status & 0xe) return false;
            if (status & 1) {
                if (!write) value = uint8_t(readReg(map, offset + 0x18));
                return true;
            }
            IODelay(1);
        }
        return false;
    }

    bool set(unsigned reg, uint8_t value) const { return byte(reg, value, true); }
};

unsigned findApid(IOMemoryMap *table, unsigned offset, IOMemoryMap *owners,
    unsigned ownerOffset, unsigned count, bool v8, unsigned ppid)
{
    unsigned found = count;
    for (unsigned i = 0; i < count; ++i) {
        const uint32_t channel = readReg(table, offset + 4 * i);
        const unsigned id = v8 ? channel & 0x1fff : (channel >> 8) & 0xfff;
        if (!channel || id != ppid || (readReg(owners, ownerOffset + 4 * i) & 7)) continue;
        if (found != count) return count;
        found = i;
    }
    return found;
}

bool enableAvdd(const SpmiPeripheral &gpio, bool vddiReady)
{
    uint8_t type, subtype, mode, source = 0, vin, in, out, enable;
    if (!gpio.byte(4, type) || type != 0x10 || !gpio.byte(5, subtype)) return false;
    const bool lv = subtype >= 0x10 && subtype <= 0x15;
    if (!lv && subtype != 1 && subtype != 5 && subtype != 9 && subtype != 0xd) return false;
    if (!gpio.byte(0x40, mode) || (lv && !gpio.byte(0x44, source)) ||
        !gpio.byte(0x41, vin) || !gpio.byte(0x43, in) || !gpio.byte(0x45, out) || !gpio.byte(0x46, enable)) return false;
    IOLog("Infiniti Touch: AVDD apid=%u subtype=%02x mode=%02x source=%02x vin=%02x in=%02x out=%02x en=%02x\n",
        gpio.apid, subtype, mode, source, vin, in, out, enable);
    if (!vddiReady) return false;
    const uint8_t targetMode = lv ? 1 : 0x11;
    if (mode != targetMode || (lv && source != 0x80) || vin != 1 || in || out != 2 || !(enable & 0x80)) {
        if ((vin != 1 && !gpio.set(0x41, 1)) || (in && !gpio.set(0x43, 0)) ||
            (out != 2 && !gpio.set(0x45, 2))) return false;
        if ((lv && !gpio.set(0x44, 0x80)) || !gpio.set(0x40, targetMode) ||
            !gpio.set(0x46, enable | 0x80)) return false;
        IOSleep(200);
    }
    const bool readOk = gpio.byte(0x40, mode) && (!lv || gpio.byte(0x44, source)) &&
        gpio.byte(0x41, vin) && gpio.byte(0x43, in) && gpio.byte(0x45, out) && gpio.byte(0x46, enable);
    IOLog("Infiniti Touch: AVDD after read=%u mode=%02x source=%02x vin=%02x in=%02x out=%02x en=%02x\n",
        readOk, mode, source, vin, in, out, enable);
    return readOk && mode == targetMode && (!lv || source == 0x80) &&
        vin == 1 && !in && out == 2 && (enable & 0x80);
}

uint32_t findVddi(IOMemoryMap *db)
{
    constexpr unsigned header = 144, entrySize = 24;
    if (readReg(db, 4) != 0x0c0330db) return 0;
    uint32_t address = 0;
    for (unsigned i = 0; i < 8; ++i) {
        const unsigned rsc = 8 + 16 * i;
        const uint32_t typeOffset = readReg(db, rsc);
        if (!typeOffset) break;
        if ((typeOffset & 0xffff) != 4) continue;
        const unsigned start = header + (typeOffset >> 16);
        const unsigned count = readReg(db, rsc + 4) >> 16;
        if ((start & 3) || start + entrySize * count > db->getLength()) return 0;
        for (unsigned n = 0; n < count; ++n) {
            const unsigned entry = start + entrySize * n;
            if (readReg(db, entry) != 0x5f42344c || readReg(db, entry + 4) != 0x3045) continue;
            const uint32_t candidate = readReg(db, entry + 16);
            if (address || (candidate & 0xff0f000fU) != 0x00040000U) return 0;
            address = candidate;
        }
    }
    return address;
}

bool voteVddi(IOMemoryMap *rsc, uint32_t address)
{
    constexpr unsigned tcs = 0xd00, control = 0x24, status = 0x28;
    constexpr unsigned wait = 0x20, enable = 0x2c;
    constexpr uint32_t amc = 1U << 16, trigger = 1U << 24;
    const uint32_t id = readReg(rsc, 0), config = readReg(rsc, 0xc);
    const unsigned major = (id >> 16) & 0xff;
    IOLog("Infiniti Touch: DRV2 id=%08x config=%08x\n", id, config);
    if ((major != 3 && major != 4) ||
        ((config >> 12) & 0x3f) < 8 || (config >> 27) < 2) return false;
    native_infiniti_rpmh_lock();
    for (unsigned slot = 0; slot < 3; ++slot) {
        const unsigned off = tcs + slot * 0x2a0;
        const uint32_t bit = 1U << slot;
        if ((readReg(rsc, tcs + 4) & bit) || !readReg(rsc, off + status) ||
            readReg(rsc, off + control) || readReg(rsc, off + wait) || readReg(rsc, off + enable)) continue;
        static constexpr unsigned vrmOffsets[3] = {0, 8, 4};
        static constexpr uint32_t vrmValues[3] = {1800, 3, 1};
        for (unsigned i = 0; i < 3; ++i) {
            const unsigned cmd = off + 24 * i;
            writeReg(rsc, cmd + 0x34, 0x10108);
            writeReg(rsc, cmd + 0x38, address + vrmOffsets[i]);
            writeReg(rsc, cmd + 0x3c, vrmValues[i]);
        }
        writeReg(rsc, off + wait, 7);
        writeReg(rsc, off + enable, 7);
        writeReg(rsc, off + control, amc);
        writeReg(rsc, off + control, amc | trigger);
        for (unsigned i = 0; i < 5000; ++i) {
            if ((readReg(rsc, tcs + 4) & bit) && readReg(rsc, off + status)) {
                constexpr uint32_t complete = 0x10100;
                const uint32_t s0 = readReg(rsc, off + 0x40);
                const uint32_t s1 = readReg(rsc, off + 0x58);
                const uint32_t s2 = readReg(rsc, off + 0x70);
                const bool ok = (s0 & complete) == complete &&
                    (s1 & complete) == complete && (s2 & complete) == complete;
                writeReg(rsc, off + control, amc);
                writeReg(rsc, off + control, 0);
                writeReg(rsc, off + enable, 0);
                writeReg(rsc, off + wait, 0);
                writeReg(rsc, tcs + 8, bit);
                native_infiniti_rpmh_unlock();
                IOLog("Infiniti Touch: L4B_E0 active vote tcs=%u acknowledged=%u st=%05x/%05x/%05x\n",
                    slot, ok, s0, s1, s2);
                return ok;
            }
            IODelay(1);
        }
        native_infiniti_rpmh_unlock();
        IOLog("Infiniti Touch: L4B_E0 active vote timed out tcs=%u\n", slot);
        return false;
    }
    native_infiniti_rpmh_unlock();
    IOLog("Infiniti Touch: DRV2 has no unused active TCS\n");
    return false;
}

struct Buttons {
    SpmiPeripheral pon{}, down{};
    unsigned mask = 0;

    void poll()
    {
        uint8_t rt;
        if (pon.byte(0x10, rt)) mask = (mask & 8) | ((rt & 0x80) >> 6) | ((rt & 0x40) >> 4);
        if (down.byte(0x10, rt)) mask = (mask & 6) | ((rt & 1) ? 0 : 8);
        if (buttonsSink) buttonsSink(mask);
    }
};

bool powerTouch(Buttons &buttons, IOMemoryMap *&observer)
{
    auto *core = mapRegisters(0x0c400000, false, 0x3000);
    auto *table = mapRegisters(0x0c403000, false, 0x8000);
    auto *owners = mapRegisters(0x0c426000, false, 0xc000);
    observer = mapRegisters(0x0c4c0000, true, 0x40000);
    auto *writer = mapRegisters(0x0c900000, true, 0x400000);
    auto *db = mapRegisters(0x81c60000, false, 0x20000);
    auto *rsc = mapRegisters(0x18920000, true, 0x10000);
    bool ok = false;
    if (core && table && owners && observer) {
        const uint32_t ver = readReg(core, 0);
        const bool v8 = (ver >> 28) == 8;
        const unsigned count = readReg(core, 4) & (v8 ? 0x1fff : 0x7ff);
        IOLog("Infiniti Touch: SPMI arb=%08x bus0 channels=%u\n", ver, count);
        if ((v8 || (ver >> 28) == 7) && count && count <= (v8 ? 8192U : 1024U)) {
            const unsigned stride = v8 ? 0x200 : 0x1000;
            auto apid = [&](unsigned ppid) { return findApid(v8 ? table : core,
                v8 ? 0 : 0x2000, owners, v8 ? 0x4000 : 0, count, v8, ppid); };
            const unsigned pon = apid(0x013), avdd = apid(0x390);
            uint8_t rt;
            const SpmiPeripheral ponReader{observer, nullptr, pon, stride};
            if (pon != count && ponReader.byte(0x10, rt)) {
                buttons.pon = ponReader;
                IOLog("Infiniti Touch: PON apid=%u INT_RT_STS=%02x\n", pon, rt);
            } else IOLog("Infiniti Touch: PON observer unavailable apid=%u\n", pon);
            const unsigned down = apid(0x18d);
            const SpmiPeripheral downReader{observer, nullptr, down, stride};
            const bool downIdleHigh = down != count && downReader.byte(0x10, rt) && (rt & 1);
            if (downIdleHigh) buttons.down = downReader;
            IOLog("Infiniti Touch: VolDown apid=%u idle-high=%u\n", down, downIdleHigh);
            const uint32_t vddi = db ? findVddi(db) : 0;
            IOLog("Infiniti Touch: cmd-db L4B_E0=%08x AVDD apid=%u\n", vddi, avdd);
            if (avdd != count && writer && rsc)
                ok = enableAvdd(SpmiPeripheral{observer, writer, avdd, stride}, vddi && voteVddi(rsc, vddi));
        }
    }
    IOMemoryMap *maps[] = {core, table, owners, writer, db, rsc};
    for (auto *map : maps) {
        if (map) map->release();
    }
    IOLog("Infiniti Touch: power rails ready=%u\n", ok);
    return ok;
}

int readPacket(geni_spi &spi, Packet &p, IOMemoryMap *gpio)
{
    p.head[0] = 0;
    p.length = 0;
    uint8_t dummy[maxPayload + 3], rx[maxPayload + 3];
    __builtin_memset(dummy, 0xff, sizeof(dummy));
    static unsigned rawLogs;
    auto receive = [&](unsigned bytes) {
        const bool trace = rawLogs < 5;
        const int rc = geni_spi_transfer(&spi, dummy, rx, bytes, 0);
        if (trace) {
            IOLog("Infiniti Touch: SPI rx[%u] len=%u irq=%u rc=%d\n",
                ++rawLogs, bytes, readReg(gpio, gpioIrq) & 1, rc);
        }
        return rc;
    };
    constexpr unsigned firstRead = 9;
    int rc = receive(firstRead);
    if (rc) return rc;
    __builtin_memcpy(p.head, rx, sizeof(p.head));
    p.length = le16(p.head + 2);
    if (p.head[0] != marker || p.length > maxPayload) return GENI_ERR_PROTO;
    if (p.head[1] == 0 || p.head[1] == 2) return GENI_ERR_NOTSUP;
    if (p.head[1] == statusContinued || p.head[1] == 0xff) return GENI_ERR_PROTO;
    unsigned initial = p.length < firstRead - 4 ? p.length : firstRead - 4;
    __builtin_memcpy(p.payload, rx + 4, initial);
    unsigned left = p.length - initial;
    if (!left) return p.length == firstRead - 4 || rx[4 + p.length] == padding ? 0 : GENI_ERR_PROTO;
    IODelay(30);
    rc = receive(left + 3);
    if (rc) return rc;
    if (rx[0] != marker || rx[1] != statusContinued || rx[left + 2] != padding) return GENI_ERR_PROTO;
    __builtin_memcpy(p.payload + initial, rx + 2, left);
    return 0;
}

int waitPacket(geni_spi &spi, Packet &p, uint8_t code, IOMemoryMap *gpio, bool identifyCommand = false)
{
    for (unsigned i = 0; i < 25; ++i) {
        if (i || identifyCommand || code != identify) IOSleep(20);
        const int rc = readPacket(spi, p, gpio);
        if (!rc && (p.head[1] == code || (identifyCommand && p.head[1] == statusOK && p.length >= 24))) return 0;
        if (rc && rc != GENI_ERR_NOTSUP && rc != GENI_ERR_PROTO) return rc;
    }
    return GENI_ERR_TIMEOUT;
}

int command(geni_spi &spi, IOMemoryMap *gpio, Packet &p, uint8_t cmd,
    const uint8_t *data, unsigned length, uint8_t reply = statusOK)
{
    uint8_t tx[maxPayload + 3] = {cmd, uint8_t(length), uint8_t(length >> 8)};
    if (length > maxPayload) return GENI_ERR_PARAM;
    if (length) __builtin_memcpy(tx + 3, data, length);
    int rc = geni_spi_transfer(&spi, tx, nullptr, length + 3, 0);
    return rc ? rc : waitPacket(spi, p, reply, gpio, cmd == 0x02);
}

struct Contact { uint32_t x, y; };

constexpr unsigned kTouchActivePollMs = 2;
constexpr unsigned kTouchIdlePollMs = 4;
constexpr unsigned kTouchMidIdlePollMs = 8;
constexpr unsigned kTouchIrqActiveTimeoutMs = 16;
constexpr unsigned kTouchIrqIdleTimeoutMs = 50;
constexpr uint64_t kTouchDeepIdleAfterMs = 1000;
constexpr unsigned kButtonPollMs = 40;
constexpr unsigned kSleepButtonPollMs = 60;
constexpr unsigned kSleepButtonGraceMs = 250;
constexpr unsigned kIdleSpiPollMs = 2000;
constexpr uint32_t kTouchBoostMoveThreshold = 4;
constexpr uint32_t kMaxSpuriousIrqStreak = 32;

// SM8850 (pinctrl-kaanapali) TLMM GPIO_INTR_CFG (+0x8):
// [0] ENABLE, [1] POLARITY (1=falling with NEG_EDGE), [3:2] DETECT (2=NEG_EDGE),
// [4] RAW_STATUS_EN, [11:8] TARGET_PROC (3=APPS/KPSS, 7=NONE).
constexpr uint32_t kTlmmIntrEnable = 1U << 0;
constexpr uint32_t kTlmmIntrPolarity = 1U << 1;
constexpr uint32_t kTlmmIntrDetectNegEdge = 2U << 2;
constexpr uint32_t kTlmmIntrRawStatusEn = 1U << 4;
constexpr uint32_t kTlmmIntrCtrlMask = 0x1fU;
constexpr uint32_t kTlmmIntrTargetMask = 0xfU << 8;
constexpr uint32_t kTlmmIntrTargetApps = 3U << 8;
constexpr uint32_t kTlmmIntrTargetNone = 7U << 8;
constexpr uint32_t kTlmmIntrLatchOnlyBits =
    kTlmmIntrRawStatusEn | kTlmmIntrDetectNegEdge | kTlmmIntrPolarity;
constexpr uint32_t kTlmmIntrArmedBits =
    kTlmmIntrTargetApps | kTlmmIntrLatchOnlyBits | kTlmmIntrEnable;

constexpr uint32_t buildTlmmIntrCfg(uint32_t current, bool enableIrq, bool enableLatch)
{
    const uint32_t base = current & ~(kTlmmIntrCtrlMask | kTlmmIntrTargetMask);
    if (enableIrq) return base | kTlmmIntrArmedBits;
    if (enableLatch) return base | kTlmmIntrTargetNone | kTlmmIntrLatchOnlyBits;
    return base | kTlmmIntrTargetNone;
}

constexpr bool touchMovedEnough(
    const Contact (&points)[maxContacts],
    const Contact (&anchor)[maxContacts],
    unsigned mask)
{
    for (unsigned id = 0; id < maxContacts; ++id) {
        if (!(mask & (1U << id))) continue;
        const uint32_t dx = points[id].x >= anchor[id].x ? points[id].x - anchor[id].x : anchor[id].x - points[id].x;
        const uint32_t dy = points[id].y >= anchor[id].y ? points[id].y - anchor[id].y : anchor[id].y - points[id].y;
        if (dx + dy >= kTouchBoostMoveThreshold) return true;
    }
    return false;
}

struct TouchSleepDecision {
    bool skipTouch;
    bool clearContacts;
    bool resetSpiOnWake;
    unsigned sleepMs;
};

constexpr unsigned touchIdlePollMsForAge(uint64_t idleMs)
{
    return (idleMs >= kTouchDeepIdleAfterMs) ? kTouchMidIdlePollMs : kTouchIdlePollMs;
}

constexpr TouchSleepDecision decideTouchSleepStep(
    bool sleeping,
    bool wasSleeping,
    bool hadContacts,
    bool irqLow,
    unsigned buttonMask,
    bool inButtonWakeGrace,
    uint64_t idleMs = 0,
    bool irqArmed = false)
{
    if (sleeping) {
        const unsigned delayMs = (buttonMask || inButtonWakeGrace)
            ? kButtonPollMs
            : kSleepButtonPollMs;
        return {true, hadContacts, false, delayMs};
    }
    if (irqArmed) {
        const unsigned timeoutMs = (hadContacts || irqLow)
            ? kTouchIrqActiveTimeoutMs
            : kTouchIrqIdleTimeoutMs;
        return {false, false, wasSleeping, timeoutMs};
    }
    const unsigned delayMs = (hadContacts || irqLow)
        ? kTouchActivePollMs
        : (wasSleeping ? kTouchIdlePollMs : touchIdlePollMsForAge(idleMs));
    return {false, false, wasSleeping, delayMs};
}

struct TouchIrqState {
    IOMemoryMap *gpio = nullptr;
    uint64_t pendingTimestampAbs = 0;
    uint32_t armed = 0;
    uint32_t stormMasked = 0;
    uint32_t spuriousStreak = 0;
    uint32_t irqHits = 0;
    uint32_t spuriousTotal = 0;
    uint32_t savedIntrCfg = 0;
    bool savedValid = false;
    bool registered = false;
};

TouchIrqState gTouchIrq{};
uint32_t gTouchWaitChan = 0;

void touchIrqIsr(void *ctx)
{
    auto *st = static_cast<TouchIrqState *>(ctx);
    if (!st || !__atomic_load_n(&st->armed, __ATOMIC_ACQUIRE)) return;
    auto *gpio = st->gpio;
    if (!gpio) return;
    if (readReg(gpio, gpioIrqIntrStatus) & 1U) {
        const uint64_t ts = mach_absolute_time();
        writeReg(gpio, gpioIrqIntrStatus, 0);
        __atomic_store_n(&st->spuriousStreak, 0U, __ATOMIC_RELAXED);
        __atomic_fetch_add(&st->irqHits, 1U, __ATOMIC_RELAXED);
        const uint64_t stamped = ts ? ts : 1ULL;
        uint64_t expected = 0;
        (void)__atomic_compare_exchange_n(&st->pendingTimestampAbs, &expected, stamped,
            false, __ATOMIC_RELEASE, __ATOMIC_RELAXED);
        thread_wakeup(&gTouchWaitChan);
        return;
    }
    __atomic_fetch_add(&st->spuriousTotal, 1U, __ATOMIC_RELAXED);
    const uint32_t streak = __atomic_add_fetch(&st->spuriousStreak, 1U, __ATOMIC_RELAXED);
    if (streak >= kMaxSpuriousIrqStreak) {
        const uint32_t cur = readReg(gpio, gpioIrqIntrCfg);
        writeReg(gpio, gpioIrqIntrCfg, buildTlmmIntrCfg(cur, false, true));
        writeReg(gpio, gpioIrqIntrStatus, 0);
        __atomic_store_n(&st->armed, 0U, __ATOMIC_RELEASE);
        __atomic_store_n(&st->stormMasked, 1U, __ATOMIC_RELEASE);
        if (armcpu_spi_mask) (void)armcpu_spi_mask(kTouchTlmmIntid, true);
        thread_wakeup(&gTouchWaitChan);
    }
}

void disarmTouchIrq(IOMemoryMap *gpio, bool maskSharedSpi = false)
{
    __atomic_store_n(&gTouchIrq.armed, 0U, __ATOMIC_RELEASE);
    __atomic_store_n(&gTouchIrq.pendingTimestampAbs, 0ULL, __ATOMIC_RELEASE);
    if (gpio) {
        const uint32_t cur = readReg(gpio, gpioIrqIntrCfg);
        writeReg(gpio, gpioIrqIntrCfg, buildTlmmIntrCfg(cur, false, false));
        writeReg(gpio, gpioIrqIntrStatus, 0);
    }
    if (maskSharedSpi && gTouchIrq.registered && armcpu_spi_mask) {
        (void)armcpu_spi_mask(kTouchTlmmIntid, true);
    }
}

bool armTouchIrq(IOMemoryMap *gpio)
{
    if (!gpio) return false;
    const uint32_t before = readReg(gpio, gpioIrqIntrCfg);
    if (!gTouchIrq.savedValid) {
        gTouchIrq.savedIntrCfg = before;
        gTouchIrq.savedValid = true;
    }
    gTouchIrq.gpio = gpio;
    __atomic_store_n(&gTouchIrq.pendingTimestampAbs, 0ULL, __ATOMIC_RELEASE);
    writeReg(gpio, gpioIrqIntrCfg, buildTlmmIntrCfg(before, false, true));
    writeReg(gpio, gpioIrqIntrStatus, 0);

    IOReturn regRc = kIOReturnUnsupported;
    if (!__atomic_load_n(&gTouchIrq.stormMasked, __ATOMIC_ACQUIRE)) {
        if (gTouchIrq.registered) {
            regRc = kIOReturnSuccess;
        } else if (armcpu_spi_share) {
            __atomic_store_n(&gTouchIrq.spuriousStreak, 0U, __ATOMIC_RELAXED);
            __atomic_store_n(&gTouchIrq.armed, 1U, __ATOMIC_RELEASE);
            regRc = armcpu_spi_share(kTouchTlmmIntid, touchIrqIsr, &gTouchIrq);
            if (regRc == kIOReturnSuccess) {
                gTouchIrq.registered = true;
            } else {
                __atomic_store_n(&gTouchIrq.armed, 0U, __ATOMIC_RELEASE);
            }
        }
    }
    if (gTouchIrq.registered && !__atomic_load_n(&gTouchIrq.stormMasked, __ATOMIC_ACQUIRE)) {
        __atomic_store_n(&gTouchIrq.spuriousStreak, 0U, __ATOMIC_RELAXED);
        const uint32_t armedCfg = buildTlmmIntrCfg(before, true, true);
        writeReg(gpio, gpioIrqIntrCfg, armedCfg & ~kTlmmIntrEnable);
        writeReg(gpio, gpioIrqIntrStatus, 0);
        __atomic_store_n(&gTouchIrq.armed, 1U, __ATOMIC_RELEASE);
        writeReg(gpio, gpioIrqIntrCfg, armedCfg);
        IOLog("Infiniti Touch: IRQ ready intid=%u intr_cfg=%#x->%#x (edge-ts) timeout=%ums/%ums\n",
            kTouchTlmmIntid, before, readReg(gpio, gpioIrqIntrCfg),
            kTouchIrqActiveTimeoutMs, kTouchIrqIdleTimeoutMs);
        return true;
    }
    __atomic_store_n(&gTouchIrq.armed, 0U, __ATOMIC_RELEASE);
    writeReg(gpio, gpioIrqIntrCfg, buildTlmmIntrCfg(before, false, true));
    writeReg(gpio, gpioIrqIntrStatus, 0);
    IOLog("Infiniti Touch: IRQ fallback rc=%#x storm=%u intr_cfg=%#x->%#x active=%ums idle=%ums/%ums\n",
        regRc, __atomic_load_n(&gTouchIrq.stormMasked, __ATOMIC_RELAXED),
        before, readReg(gpio, gpioIrqIntrCfg),
        kTouchActivePollMs, kTouchIdlePollMs, kTouchMidIdlePollMs);
    return false;
}

bool resumeTouchIrqFromSleep(IOMemoryMap *gpio)
{
    if (!gpio) return false;
    const uint32_t cur = readReg(gpio, gpioIrqIntrCfg);
    __atomic_store_n(&gTouchIrq.pendingTimestampAbs, 0ULL, __ATOMIC_RELEASE);
    if (gTouchIrq.registered && !__atomic_load_n(&gTouchIrq.stormMasked, __ATOMIC_ACQUIRE)) {
        __atomic_store_n(&gTouchIrq.spuriousStreak, 0U, __ATOMIC_RELAXED);
        const uint32_t armedCfg = buildTlmmIntrCfg(cur, true, true);
        writeReg(gpio, gpioIrqIntrCfg, armedCfg & ~kTlmmIntrEnable);
        writeReg(gpio, gpioIrqIntrStatus, 0);
        __atomic_store_n(&gTouchIrq.armed, 1U, __ATOMIC_RELEASE);
        writeReg(gpio, gpioIrqIntrCfg, armedCfg);
        return true;
    }
    __atomic_store_n(&gTouchIrq.armed, 0U, __ATOMIC_RELEASE);
    writeReg(gpio, gpioIrqIntrCfg, buildTlmmIntrCfg(cur, false, true));
    writeReg(gpio, gpioIrqIntrStatus, 0);
    return false;
}

bool hasPendingTouchWork(IOMemoryMap *gpio, bool irqArmed, bool latchEnabled, bool allowLevelBypass)
{
    if (__atomic_load_n(&gTouchIrq.pendingTimestampAbs, __ATOMIC_ACQUIRE) != 0ULL) return true;
    if (irqArmed && __atomic_load_n(&gTouchIrq.stormMasked, __ATOMIC_ACQUIRE) != 0U) return true;
    if (latchEnabled && !irqArmed && (readReg(gpio, gpioIrqIntrStatus) & 1U)) return true;
    return allowLevelBypass && !(readReg(gpio, gpioIrq) & 1U);
}

void touchWaitAwake(unsigned ms, IOMemoryMap *gpio, bool irqArmed, bool latchEnabled, bool allowLevelBypass)
{
    if (!ms) return;
    if (hasPendingTouchWork(gpio, irqArmed, latchEnabled, allowLevelBypass) ||
        native_infiniti_display_is_sleeping()) {
        return;
    }
    uint64_t deadline = 0;
    clock_interval_to_deadline(ms, NSEC_PER_MSEC, &deadline);
    (void)assert_wait_deadline_with_leeway(&gTouchWaitChan, THREAD_UNINT,
        TIMEOUT_URGENCY_SYS_CRITICAL, deadline, 0);
    if (hasPendingTouchWork(gpio, irqArmed, latchEnabled, allowLevelBypass) ||
        native_infiniti_display_is_sleeping()) {
        clear_wait(current_thread(), THREAD_AWAKENED);
        return;
    }
    (void)thread_block(THREAD_CONTINUE_NULL);
}

void touchWaitDisplayWake()
{
    if (!native_infiniti_display_is_sleeping()) return;
    if (assert_wait(&gTouchWaitChan, THREAD_UNINT) != THREAD_WAITING) return;
    // A display edge before wait registration is not queued by XNU.
    if (!native_infiniti_display_is_sleeping()) {
        clear_wait(current_thread(), THREAD_AWAKENED);
        return;
    }
    (void)thread_block(THREAD_CONTINUE_NULL);
}

void publish(const Contact (&contacts)[maxContacts], unsigned mask)
{
    __atomic_add_fetch(&native_touch_seq, 1, __ATOMIC_ACQ_REL);
    unsigned n = 0;
    for (unsigned id = 0; id < maxContacts; ++id) {
        if (!(mask & (1U << id))) continue;
        __atomic_store_n(&native_touch_ids[n], id, __ATOMIC_RELAXED);
        __atomic_store_n(&native_touch_xs[n], contacts[id].x, __ATOMIC_RELAXED);
        __atomic_store_n(&native_touch_ys[n++], contacts[id].y, __ATOMIC_RELAXED);
    }
    __atomic_store_n(&native_touch_count, n, __ATOMIC_RELAXED);
    __atomic_add_fetch(&native_touch_seq, 1, __ATOMIC_RELEASE);
}

struct TouchWireTrace {
    uint64_t classes = 0;
    unsigned seen = 0, repeated = 0;

    void observe(unsigned kind, unsigned bit)
    {
        // One four-bit count per wire class; at most ten records total.
        classes += 1ULL << (4 * kind);
        repeated += (seen & bit) != 0;
        seen |= bit;
    }
};

enum class TouchDecode { ok, length, slot, duplicate, range };

constexpr unsigned kTcmFinger = 1, kTcmGlovedFinger = 2;

TouchDecode decodeTouchReport(const Packet &p, unsigned boundX, unsigned boundY,
    Contact (&points)[maxContacts], unsigned &mask, TouchWireTrace *trace)
{
    if (p.length > maxContacts * 5 || p.length % 5) return TouchDecode::length;
    for (unsigned i = 0; i < p.length; i += 5) {
        const uint8_t *entry = p.payload + i;
        const unsigned id = entry[0] & 15, kind = entry[0] >> 4;
        if (id >= maxContacts) return TouchDecode::slot;
        const unsigned bit = 1U << id;
        if (mask & bit) return TouchDecode::duplicate;
        if (trace) trace->observe(kind, bit);
        // The S3910 firmware-decoded path reports only finger and glove as tips.
        // Other classes do not require in-range touch coordinates.
        if (kind != kTcmFinger && kind != kTcmGlovedFinger) continue;
        const unsigned x = le16(entry + 1), y = le16(entry + 3);
        if (x > boundX || y > boundY) return TouchDecode::range;
        points[id] = {x, y};
        mask |= bit;
    }
    return TouchDecode::ok;
}

constexpr unsigned kTouchTraceLimit = 128;
unsigned touchTraceRemaining;

int pollTouch(geni_spi &spi, IOMemoryMap *gpio, unsigned boundX, unsigned boundY, Buttons *buttons,
    InfinitiTouchTraceSinkFn traceSink = nullptr)
{
    unsigned previous = 0, errors = 0, consecutiveNoReport = 0;
    uint64_t previousClasses = 0;
    unsigned previousRepeats = 0;
    bool previousDeliveryFailed = false;
    int failure = GENI_ERR_PROTO;
    uint64_t buttonInterval = 0, idleSpiInterval = 0, wakeGraceSpan = 0, oneMsTicks = 0;
    uint64_t lastButtonPoll = mach_absolute_time(), lastSpiPoll = 0, lastButtonActivity = 0;
    uint64_t lastTouchActivity = lastButtonPoll;
    bool didInitialPoll = false, wasSleeping = false, hasButtonActivity = false, stormLogged = false;
    bool irqArmed = (__atomic_load_n(&gTouchIrq.armed, __ATOMIC_ACQUIRE) != 0U);
    bool latchEnabled = true;
    nanoseconds_to_absolutetime(kButtonPollMs * NSEC_PER_MSEC, &buttonInterval);
    nanoseconds_to_absolutetime(kIdleSpiPollMs * NSEC_PER_MSEC, &idleSpiInterval);
    nanoseconds_to_absolutetime(kSleepButtonGraceMs * NSEC_PER_MSEC, &wakeGraceSpan);
    nanoseconds_to_absolutetime(NSEC_PER_MSEC, &oneMsTicks);
    Contact boostAnchor[maxContacts]{};
    while (errors < 8) {
        if (irqArmed && __atomic_load_n(&gTouchIrq.stormMasked, __ATOMIC_ACQUIRE) != 0U) {
            irqArmed = false;
            if (!stormLogged) {
                stormLogged = true;
                IOLog("Infiniti Touch: INTID %u storm-masked after %u spurious; latched zero-leeway fallback active\n",
                    kTouchTlmmIntid, __atomic_load_n(&gTouchIrq.spuriousTotal, __ATOMIC_RELAXED));
            }
        }
        const bool sleeping = native_infiniti_display_is_sleeping();
        if (sleeping) {
            const bool enteredSleep = !wasSleeping;
            if (enteredSleep) {
                wasSleeping = true;
                disarmTouchIrq(gpio, false);
                irqArmed = false;
                latchEnabled = false;
                if (previous) {
                    publish({}, 0);
                    if (touchSink) {
                        uint32_t empty[maxContacts]{};
                        touchSink(empty, empty, 0, boundX, boundY, mach_absolute_time());
                    }
                    previous = 0;
                    __builtin_memset(boostAnchor, 0, sizeof(boostAnchor));
                }
                previousClasses = 0;
                previousRepeats = 0;
                previousDeliveryFailed = false;
                if (buttons) {
                    IOLog("Infiniti Touch: display sleeping; touch/SPI/IRQ paused, poll=%ums\n",
                        kSleepButtonPollMs);
                } else {
                    IOLog("Infiniti Touch: display sleeping; touch/SPI/IRQ paused until display wake\n");
                }
            }
            if (!buttons) {
                touchWaitDisplayWake();
                continue;
            }
            if (buttonsSink) {
                const unsigned beforeMask = buttons->mask;
                buttons->poll();
                const uint64_t btnNow = mach_absolute_time();
                lastButtonPoll = btnNow;
                if (buttons->mask || buttons->mask != beforeMask) {
                    lastButtonActivity = btnNow;
                    hasButtonActivity = true;
                }
            }
            const uint64_t now = mach_absolute_time();
            const bool inWakeGrace = hasButtonActivity && (now - lastButtonActivity < wakeGraceSpan);
            const auto step = decideTouchSleepStep(
                true, !enteredSleep, previous != 0, false,
                buttons->mask, inWakeGrace, 0, false);
            IOSleep(step.sleepMs);
            continue;
        }
        if (wasSleeping) {
            wasSleeping = false;
            didInitialPoll = false;
            lastSpiPoll = 0;
            consecutiveNoReport = 0;
            irqArmed = resumeTouchIrqFromSleep(gpio);
            latchEnabled = true;
            lastTouchActivity = mach_absolute_time();
            IOLog("Infiniti Touch: display awake; resuming %s touch\n",
                irqArmed ? "IRQ" : "latched-poll");
        }
        const uint64_t preWaitNow = mach_absolute_time();
        const bool preIrqLow = !(readReg(gpio, gpioIrq) & 1U);
        const bool allowLevelBypass = (consecutiveNoReport == 0) && !errors;
        const bool prePending = hasPendingTouchWork(gpio, irqArmed, latchEnabled, false);
        if (preIrqLow || prePending || previous) lastTouchActivity = preWaitNow;
        const uint64_t idleMs = (oneMsTicks && preWaitNow >= lastTouchActivity)
            ? ((preWaitNow - lastTouchActivity) / oneMsTicks)
            : 0;
        const auto wakeStep = decideTouchSleepStep(
            false, false, previous != 0, preIrqLow, 0, false, idleMs, irqArmed);
        const bool immediateRead = !didInitialPoll || prePending || (preIrqLow && allowLevelBypass);
        if (!immediateRead) {
            const unsigned waitMs = (consecutiveNoReport && preIrqLow && wakeStep.sleepMs > kTouchActivePollMs)
                ? kTouchActivePollMs
                : wakeStep.sleepMs;
            touchWaitAwake(waitMs, gpio, irqArmed, latchEnabled, allowLevelBypass);
        }
        if (native_infiniti_display_is_sleeping()) continue;
        if (irqArmed && __atomic_load_n(&gTouchIrq.stormMasked, __ATOMIC_ACQUIRE) != 0U) {
            irqArmed = false;
            if (!stormLogged) {
                stormLogged = true;
                IOLog("Infiniti Touch: INTID %u storm-masked after %u spurious; latched zero-leeway fallback active\n",
                    kTouchTlmmIntid, __atomic_load_n(&gTouchIrq.spuriousTotal, __ATOMIC_RELAXED));
            }
        }
        const uint64_t isrTs = __atomic_exchange_n(&gTouchIrq.pendingTimestampAbs, 0ULL, __ATOMIC_ACQ_REL);
        bool hwLatched = false;
        if (!isrTs && latchEnabled && (readReg(gpio, gpioIrqIntrStatus) & 1U)) {
            writeReg(gpio, gpioIrqIntrStatus, 0);
            hwLatched = true;
        }
        const uint64_t now = mach_absolute_time();
        const uint64_t sampleTimeAbs = isrTs ? isrTs : now;
        const bool irqHigh = (readReg(gpio, gpioIrq) & 1U) != 0U;
        if (!irqHigh || isrTs || hwLatched) lastTouchActivity = now;
        if (!previous && irqHigh && !isrTs && !hwLatched && didInitialPoll && !errors &&
            now - lastSpiPoll < idleSpiInterval) {
            if (buttons && buttonsSink && now - lastButtonPoll >= buttonInterval) {
                lastButtonPoll = now;
                buttons->poll();
            }
            continue;
        }
        lastSpiPoll = now;
        didInitialPoll = true;
        Packet p{};
        const int rc = readPacket(spi, p, gpio);
        if (rc == GENI_ERR_NOTSUP || (irqHigh && rc == GENI_ERR_PROTO &&
            (p.head[0] == 0 || p.head[0] == 0xff))) {
            if (!irqHigh) ++consecutiveNoReport;
            else consecutiveNoReport = 0;
            continue;
        }
        if (rc) {
            if (!errors) IOLog("Infiniti Touch: read failed rc=%d\n", rc);
            ++errors;
            failure = rc;
            continue;
        }
        if (p.head[1] == identify) {
            IOLog("Infiniti Touch: unexpected identify len=%u; reconnecting\n", p.length);
            break;
        }
        if (p.head[1] != touchReport) continue;
        Contact points[maxContacts]{};
        unsigned mask = 0;
        TouchWireTrace wire;
        const bool tracing = touchTraceRemaining != 0;
        const auto decoded = decodeTouchReport(p, boundX, boundY, points, mask, tracing ? &wire : nullptr);
        if (decoded != TouchDecode::ok) {
            if (!errors) IOLog("Infiniti Touch: invalid report len=%u reason=%u\n", p.length, unsigned(decoded));
            ++errors;
            continue;
        }
        errors = 0;
        consecutiveNoReport = 0;
        if (native_infiniti_display_is_sleeping()) continue;
        const bool capture = tracing && (mask != previous || wire.classes != previousClasses ||
            wire.repeated != previousRepeats || previousDeliveryFailed);
        const uint64_t decodedAt = capture ? mach_absolute_time() : 0;
        previousClasses = wire.classes;
        previousRepeats = wire.repeated;
        if (mask || previous) lastTouchActivity = now;
        publish(points, mask);
        InfinitiTouchTraceStats trace;
        uint64_t submitAt = 0;
        const bool maskChanged = mask != previous;
        const bool boostDue = maskChanged || (mask && touchMovedEnough(points, boostAnchor, mask));
        if (boostDue && !native_infiniti_display_is_sleeping()) {
            native_infiniti_note_touch_activity();
            native_infiniti_gpu_note_touch_activity();
            __builtin_memcpy(boostAnchor, points, sizeof(boostAnchor));
        }
        if (touchSink) {
            uint32_t xs[maxContacts]{}, ys[maxContacts]{};
            for (unsigned id = 0; id < maxContacts; ++id) {
                xs[id] = points[id].x;
                ys[id] = points[id].y;
            }
            if (capture) submitAt = mach_absolute_time();
            if (capture && traceSink) traceSink(xs, ys, mask, boundX, boundY, sampleTimeAbs, &trace);
            else touchSink(xs, ys, mask, boundX, boundY, sampleTimeAbs);
        }
        if (capture) {
            const uint64_t sinkTicks = submitAt ? mach_absolute_time() - submitAt : 0;
            previousDeliveryFailed = trace.attempted && trace.status != 0;
            --touchTraceRemaining;
            IOLog("Infiniti Touch: contact-trace n=%u classes=%#llx repeats=%u active=%u add=%u drop=%u "
                "hid_tip=%u hid_up=%u hid_count=%u observed=%u attempted=%u rc=%#x source=%s "
                "wait_ticks=%llu read_ticks=%llu sink_ticks=%llu\n",
                kTouchTraceLimit - touchTraceRemaining, static_cast<unsigned long long>(wire.classes), wire.repeated,
                unsigned(__builtin_popcount(mask)), unsigned(__builtin_popcount(mask & ~previous)),
                unsigned(__builtin_popcount(previous & ~mask)), trace.tips, trace.lifts, trace.records,
                unsigned(touchSink && traceSink), unsigned(trace.attempted), unsigned(trace.status),
                isrTs ? "irq" : hwLatched ? "latch" : "poll",
                static_cast<unsigned long long>(now - sampleTimeAbs),
                static_cast<unsigned long long>(decodedAt - now), static_cast<unsigned long long>(sinkTicks));
        }
        previous = mask;
    }
    publish({}, 0);
    if (touchSink) {
        uint32_t empty[maxContacts]{};
        touchSink(empty, empty, 0, boundX, boundY, mach_absolute_time());
    }
    IOLog("Infiniti Touch: polling stopped errors=%u irq_hits=%u spurious=%u\n",
        errors, __atomic_load_n(&gTouchIrq.irqHits, __ATOMIC_RELAXED),
        __atomic_load_n(&gTouchIrq.spuriousTotal, __ATOMIC_RELAXED));
    return failure;
}

bool clocksOn(IOMemoryMap *gcc)
{
    return !((readReg(gcc, 0x3550) | readReg(gcc, 0x3564) |
        readReg(gcc, 0x3548) | readReg(gcc, 0x354c)) & clockOff);
}

int runTouch(IOMemoryMap *se, IOMemoryMap *wrapper, IOMemoryMap *gpio, IOMemoryMap *halt, Buttons *buttons)
{
    geni_spi spi{};
    spi.se = {se, readReg, writeReg, delay};
    spi.wrapper = {wrapper, readReg, nullptr, nullptr};
    spi.poll_limit = 5000;
    spi.poll_only = 1;
    int rc = geni_spi_read_info(&spi);
    if (rc) return rc;
    IOLog("Infiniti Touch: GENI fw=%08x if_disable=%08x status=%08x protocol=%u wrapper=%08x\n",
        spi.info.fw_revision, spi.info.if_disable, spi.info.geni_status, spi.info.protocol, spi.info.qup_hw_version);
    if (spi.info.fifo_disabled) {
        IOLog("Infiniti Touch: FIFO disabled; QUP4 SMMU SID=0x523, no owned IOVA mapping\n");
        return GENI_ERR_NOTSUP;
    }
    const uint32_t cfg = readReg(halt, 0x1018);
    if ((cfg & 0x3700) || (spi.info.geni_status & 0x1001)) {
        IOLog("Infiniti Touch: SE busy or RCG not XO integer mode cfg=%08x\n", cfg);
        return GENI_ERR_NOTSUP;
    }
    const unsigned hid = cfg & 31;
    const unsigned source = hid ? (38400000U / (hid + 1)) : 19200000U;
    if ((rc = geni_spi_init(&spi)) || (rc = geni_spi_setup(&spi, 0, 0)) ||
        (rc = geni_spi_set_clock(&spi, 9600000, source, 0))) return rc;
    writeReg(se, spiDelayCounters, 50U << 10);

    const uint32_t reset = readReg(gpio, gpioReset), irqCfg = readReg(gpio, gpioIrq - 4);
    if ((reset | irqCfg) & 0x3c) return GENI_ERR_NOTSUP;
    disarmTouchIrq(gpio, false);
    writeReg(gpio, gpioIrq - 4, (irqCfg & ~0x203U) | 3U);
    writeReg(gpio, gpioReset + 4, 0);
    writeReg(gpio, gpioReset, reset | (1U << 9));
    IOSleep(15);
    writeReg(gpio, gpioReset + 4, 2);
    IOSleep(120);
    IOLog("Infiniti Touch: reset released irq=%u irq_cfg=%08x->%08x delay=%08x\n", readReg(gpio, gpioIrq) & 1,
        irqCfg, readReg(gpio, gpioIrq - 4), readReg(se, spiDelayCounters));

    Packet p{};
    rc = waitPacket(spi, p, identify, gpio);
    if (rc) rc = command(spi, gpio, p, 0x02, nullptr, 0, identify);
    if (rc || p.length < 24) return rc ? rc : GENI_ERR_PROTO;
    const unsigned mode = p.payload[1], maxWrite = le16(p.payload + 22);
    const unsigned build = le16(p.payload + 18) | (le16(p.payload + 20) << 16);
    char part[17]{};
    for (unsigned i = 0; i < 16; ++i) {
        const uint8_t c = p.payload[i + 2];
        part[i] = c == 0 || (c >= 32 && c <= 126) ? char(c) : '?';
    }
    IOLog("Infiniti Touch: TCM v%u mode=%u build=%u part=%s max_write=%u\n", p.payload[0], mode, build, part, maxWrite);
    if (mode != 1) return GENI_ERR_PROTO;
    rc = command(spi, gpio, p, 0x20, nullptr, 0);
    if (rc || p.length < 38 || le16(p.payload + 2)) return rc ? rc : GENI_ERR_PROTO;
    const unsigned x = le16(p.payload + 32), y = le16(p.payload + 34), objects = le16(p.payload + 36);
    const unsigned configSize = le16(p.payload + 12);
    IOLog("Infiniti Touch: max_x=%u max_y=%u max_objects=%u config_size=%u\n", x, y, objects, configSize);
    if (!x || !y || x > maxX || y > maxY || !objects || objects > maxContacts ||
        configSize < sizeof(reportConfig) || configSize > maxPayload ||
        (maxWrite && configSize + 3 > maxWrite)) return GENI_ERR_NOTSUP;
    uint8_t config[maxPayload]{};
    __builtin_memcpy(config, reportConfig, sizeof(reportConfig));
    if ((rc = command(spi, gpio, p, 0x26, config, configSize))) return rc;
    if ((rc = command(spi, gpio, p, 0x25, nullptr, 0))) return rc;
    if (p.length < sizeof(reportConfig) || __builtin_memcmp(p.payload, reportConfig, sizeof(reportConfig)))
        return GENI_ERR_PROTO;
    if ((rc = command(spi, gpio, p, 0x05, &touchReport, 1))) return rc;
    const bool irqArmed = armTouchIrq(gpio);
    native_infiniti_log_stage(irqArmed ? "S3910 TCMv1 IRQ ready" : "S3910 TCMv1 polling ready");
    IOLog("Infiniti Touch: ready mode=%s prio=%d idle=%ums active=%ums idle_spi=%ums sleep_buttons=%ums\n",
        irqArmed ? "irq" : "latched-poll", BASEPRI_PREEMPT,
        kTouchIdlePollMs, kTouchActivePollMs, kIdleSpiPollMs, kSleepButtonPollMs);
    rc = touchTraceRemaining && touchTraceSink ? pollTouch(spi, gpio, x, y, buttons, touchTraceSink)
                                               : pollTouch(spi, gpio, x, y, buttons);
    disarmTouchIrq(gpio, false);
    return rc;
}

struct ButtonsWorker {
    Buttons buttons{};
    IOMemoryMap *observer = nullptr;
} gButtonsWorker;

void buttonsThread(void *, wait_result_t)
{
    uint64_t wakeGraceSpan = 0, lastButtonActivity = 0;
    bool hasButtonActivity = false;
    nanoseconds_to_absolutetime(kSleepButtonGraceMs * NSEC_PER_MSEC, &wakeGraceSpan);
    for (;;) {
        if (buttonsSink) {
            const unsigned beforeMask = gButtonsWorker.buttons.mask;
            gButtonsWorker.buttons.poll();
            const uint64_t now = mach_absolute_time();
            if (gButtonsWorker.buttons.mask || gButtonsWorker.buttons.mask != beforeMask) {
                lastButtonActivity = now;
                hasButtonActivity = true;
            }
            const bool sleeping = native_infiniti_display_is_sleeping();
            const bool inWakeGrace = hasButtonActivity && (now - lastButtonActivity < wakeGraceSpan);
            const unsigned sleepMs = sleeping
                ? ((gButtonsWorker.buttons.mask || inWakeGrace) ? kButtonPollMs : kSleepButtonPollMs)
                : kButtonPollMs;
            IOSleep(sleepMs);
        } else {
            IOSleep(kSleepButtonPollMs);
        }
    }
}

void touchThread(void *, wait_result_t)
{
    native_infiniti_log_stage("S3910 bring-up enter");
    if (bootFlag("infiniti.touch-contact-trace")) touchTraceRemaining = kTouchTraceLimit;
    native_infiniti_start_hid();
    Buttons buttons;
    IOMemoryMap *observer = nullptr;
    const bool powered = powerTouch(buttons, observer);
    bool buttonsDecoupled = false;
    if (buttons.pon.observer || buttons.down.observer) {
        gButtonsWorker.buttons = buttons;
        gButtonsWorker.observer = observer;
        thread_t btnThread = nullptr;
        const kern_return_t brc = kernel_thread_start_priority(buttonsThread, nullptr, BASEPRI_KERNEL, &btnThread);
        if (brc == KERN_SUCCESS) {
            thread_deallocate(btnThread);
            buttonsDecoupled = true;
            IOLog("Infiniti Touch: buttons worker decoupled prio=%d awake=%ums sleep=%ums\n",
                BASEPRI_KERNEL, kButtonPollMs, kSleepButtonPollMs);
        } else {
            IOLog("Infiniti Touch: buttons worker start failed rc=%d; keeping idle fallback\n", brc);
        }
    }
    auto *gcc = mapRegisters(0x00120000);
    auto *halt = mapRegisters(0x001a8000);
    auto *vote = mapRegisters(0x00150000, true);
    auto *gpio = mapRegisters(0x0f19c000, true);
    auto *spiPins = mapRegisters(0x0f130000, true);
    int rc = GENI_ERR_NODEV;
    if (gcc && halt && vote && gpio && spiPins && clocksOn(gcc) && powered) {
        uint32_t beforeVote = 0;
        const auto voteReg = reinterpret_cast<volatile uint32_t *>(vote->getVirtualAddress() + 0x2018);
        const bool votedOk = infiniti_gcc_52018_mmio_rmw(
            voteReg, INFINITI_GCC_OWNER_TOUCH, branchVote, 0U, &beforeVote, nullptr) == 0;
        const bool alreadyVoted = (beforeVote & branchVote) != 0;
        unsigned elapsed = 0;
        while (votedOk && (readReg(halt, 0x1004) & clockOff) && elapsed < 5000) {
            IODelay(10);
            elapsed += 10;
        }
        if (votedOk && !(readReg(halt, 0x1004) & clockOff) && clocksOn(gcc)) {
            native_infiniti_log_stage("S3910 SE0 clock ready; reading GENI");
            auto *wrapper = mapRegisters(0x01ac0000);
            auto *se = mapRegisters(0x01a80000, true);
            if (wrapper && se) {
                uint32_t saved[4];
                bool compatible = true;
                for (unsigned i = 0; i < 4; ++i) {
                    saved[i] = readReg(spiPins, i * 0x1000);
                    if ((saved[i] & 0x3c) > 4) compatible = false;
                }
                if (compatible) {
                    for (unsigned i = 0; i < 4; ++i) {
                        const uint32_t egpioBit = (saved[i] & (1U << 11)) ? (1U << 12) : 0;
                        const uint32_t pinMask = 0x3ffU | egpioBit;
                        const uint32_t spiConfig = egpioBit | (1U << 6) | (1U << 2);
                        writeReg(spiPins, i * 0x1000, (saved[i] & ~pinMask) | spiConfig);
                        const uint32_t cfg = readReg(spiPins, i * 0x1000);
                        compatible &= (cfg & pinMask) == spiConfig;
                        IOLog("Infiniti Touch: GPIO %u SPI cfg=%08x -> %08x\n", 48 + i, saved[i], cfg);
                    }
                    if (compatible) {
                        Buttons *pollButtons = buttonsDecoupled ? nullptr : &buttons;
                        for (unsigned attempt = 0; attempt <= 8; ++attempt) {
                            if (attempt) {
                                IOLog("Infiniti Touch: reconnect %u/8 after rc=%d\n", attempt, rc);
                                IOSleep(100);
                            }
                            rc = runTouch(se, wrapper, gpio, halt, pollButtons);
                        }
                        IOLog("Infiniti Touch: reconnect exhausted 8/8 rc=%d\n", rc);
                    }
                    for (unsigned i = 0; i < 4; ++i) writeReg(spiPins, i * 0x1000, saved[i]);
                } else {
                    IOLog("Infiniti Touch: GPIO 48..51 occupied by non-SPI mux\n");
                }
            }
            if (se) se->release();
            if (wrapper) wrapper->release();
        } else {
            rc = GENI_ERR_TIMEOUT;
            IOLog("Infiniti Touch: SE0 clock refused cbcr=%08x\n", readReg(halt, 0x1004));
        }
        if (votedOk && !alreadyVoted) {
            (void)infiniti_gcc_52018_mmio_rmw(voteReg, INFINITI_GCC_OWNER_TOUCH, 0U, branchVote, nullptr, nullptr);
        }
    } else {
        IOLog("Infiniti Touch: maps, wrapper clocks or power rails not ready\n");
    }
    disarmTouchIrq(gpio, false);
    gTouchIrq.gpio = nullptr;
    if (spiPins) spiPins->release();
    if (gpio) gpio->release();
    if (vote) vote->release();
    if (halt) halt->release();
    if (gcc) gcc->release();
    IOLog("Infiniti Touch: worker exited rc=%d\n", rc);
    native_infiniti_log_stage("S3910 worker exited");
    if (!buttonsDecoupled && buttonsSink && (buttons.pon.observer || buttons.down.observer)) {
        IOLog("Infiniti Touch: continuing buttons without SPI\n");
        uint64_t wakeGraceSpan = 0, lastButtonActivity = 0;
        bool hasButtonActivity = false;
        nanoseconds_to_absolutetime(kSleepButtonGraceMs * NSEC_PER_MSEC, &wakeGraceSpan);
        for (;;) {
            const unsigned beforeMask = buttons.mask;
            buttons.poll();
            const uint64_t now = mach_absolute_time();
            if (buttons.mask || buttons.mask != beforeMask) {
                lastButtonActivity = now;
                hasButtonActivity = true;
            }
            const bool sleeping = native_infiniti_display_is_sleeping();
            const bool inWakeGrace = hasButtonActivity && (now - lastButtonActivity < wakeGraceSpan);
            const unsigned sleepMs = sleeping
                ? ((buttons.mask || inWakeGrace) ? kButtonPollMs : kSleepButtonPollMs)
                : kButtonPollMs;
            IOSleep(sleepMs);
        }
    }
    if (!buttonsDecoupled && observer) observer->release();
    thread_terminate_self();
}
}

extern "C" void native_touch_set_sink(InfinitiTouchSinkFn sink)
{
    touchSink = sink;
}

extern "C" void native_touch_set_trace_sink(InfinitiTouchTraceSinkFn sink) { touchTraceSink = sink; }
extern "C" void native_buttons_set_sink(void (*sink)(unsigned)) { buttonsSink = sink; }

extern "C" void native_infiniti_touch_display_changed(void)
{
    thread_wakeup(&gTouchWaitChan);
}

extern "C" void native_infiniti_touch_probe(void)
{
    if (!bootFlag("infiniti.touch-probe") || bootFlag("infiniti.bsd-check") ||
        bootFlag("infiniti.smp-check") || !native_infiniti_log_enabled()) return;
    __atomic_store_n(&probeArmed, true, __ATOMIC_RELEASE);
    IOLog("Infiniti Touch: armed for first swap retirement\n");
}

extern "C" void native_infiniti_touch_after_scanout(void)
{
    if (!__atomic_exchange_n(&probeArmed, false, __ATOMIC_ACQ_REL)) return;
    thread_t thread;
    const kern_return_t rc = kernel_thread_start_priority(touchThread, nullptr, BASEPRI_PREEMPT, &thread);
    if (rc == KERN_SUCCESS) thread_deallocate(thread);
    else IOLog("Infiniti Touch: worker start failed rc=%d\n", rc);
}
