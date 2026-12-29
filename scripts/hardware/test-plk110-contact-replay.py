#!/usr/bin/env python3
# SPDX-License-Identifier: BSD-2-Clause-Patent
"""Replay synthetic S3910 payloads through the real probe and HID packer.

The fake SPI/clock/IOKit transport never reads the phone or recorded coordinates.
This does not run Apple's downstream HID event driver or gesture recognizer.
"""
from pathlib import Path
import os
import subprocess
import tempfile

PACKAGE = Path(__file__).resolve().parents[2] / 'package'
probe = (PACKAGE / 'InfinitiTouchProbe.cpp').read_text()


def section(text, start, stop):
    lo = text.index(start)
    return text[lo:text.index(stop, lo)]


code = r'''
#include "InfinitiHidInput.h"
#include <cassert>
#include <cstdarg>
#include <cstdio>
#include <cstring>
#include <initializer_list>
#include <string>
#include <vector>

constexpr unsigned maxContacts = kInfinitiTouchContacts, contacts = maxContacts;
constexpr unsigned maxPayload = 256, maxX = 12719, maxY = 27719;
constexpr unsigned gpioIrq = 0x2004, gpioIrqIntrStatus = 0x200c, kTouchTlmmIntid = 240;
constexpr unsigned touchReport = 0x11, identify = 0x10, NSEC_PER_MSEC = 1000000;
constexpr int GENI_ERR_PROTO = -2, GENI_ERR_NOTSUP = -3;
using IOReturn = int;
using OSObject = void;
constexpr int kIOReturnSuccess = 0, kIOReturnNotReady = -8;
struct IOWorkLoop {
    IOReturn runAction(IOReturn (*fn)(OSObject *, void *, void *, void *, void *), OSObject *owner, void *arg) {
        return fn(owner, arg, nullptr, nullptr, nullptr);
    }
};
struct geni_spi {};
struct IOMemoryMap {};
struct Buttons { unsigned mask = 0; void poll() { assert(false); } };
''' + section(probe, 'struct Packet {', '\nstruct SpmiPeripheral') + section(
    probe, 'struct Contact {', 'constexpr uint32_t kMaxSpuriousIrqStreak') + section(
    probe, 'constexpr bool touchMovedEnough(', 'struct TouchIrqState') + r'''
struct {
    unsigned armed = 1, stormMasked = 0, irqHits = 0, spuriousTotal = 0;
    uint64_t pendingTimestampAbs = 0;
} gTouchIrq;
constexpr uint64_t startTicks = 1000, stepTicks = 200, leadTicks = 3, readTicks = 5, sinkTicks = 7;
uint64_t nowTicks;
size_t nextFrame, failFrame;
const std::vector<Packet> *frames;
InfinitiTouchSinkFn touchSink;
void (*buttonsSink)(unsigned);
unsigned cpu, gpu, deliveredTouchEpoch;
std::vector<unsigned> published;
std::vector<std::string> traces;

bool native_infiniti_display_is_sleeping() { return false; }
void native_infiniti_note_touch_activity() { ++cpu; }
void native_infiniti_gpu_note_touch_activity() { ++gpu; }
void nanoseconds_to_absolutetime(uint64_t ns, uint64_t *abs) { *abs = ns; }
uint64_t mach_absolute_time() { return nowTicks; }
unsigned readReg(IOMemoryMap *, unsigned) { return 0; }
void writeReg(IOMemoryMap *, unsigned, unsigned) { assert(false); }
void IOSleep(unsigned) { assert(false); }
void disarmTouchIrq(IOMemoryMap *, bool) { assert(false); }
bool resumeTouchIrqFromSleep(IOMemoryMap *) { assert(false); return false; }
void touchWaitAwake(unsigned, IOMemoryMap *, bool, bool, bool) { assert(false); }
void touchWaitDisplayWake() { assert(false); }
bool hasPendingTouchWork(IOMemoryMap *, bool, bool, bool) {
    nowTicks = startTicks + stepTicks * nextFrame;
    return true;
}
int readPacket(geni_spi &, Packet &p, IOMemoryMap *) {
    nowTicks += readTicks;
    if (nextFrame == frames->size()) p.head[1] = identify;
    else p = (*frames)[nextFrame++];
    gTouchIrq.pendingTimestampAbs = startTicks + stepTicks * nextFrame - leadTicks;
    return 0;
}
void publish(const Contact (&)[maxContacts], unsigned mask) { published.push_back(mask); }
void IOLog(const char *fmt, ...) {
    constexpr char prefix[] = "Infiniti Touch: contact-trace ";
    if (std::strncmp(fmt, prefix, sizeof(prefix) - 1)) return;
    char row[384];
    va_list ap;
    va_start(ap, fmt);
    const auto len = std::vsnprintf(row, sizeof(row), fmt, ap);
    va_end(ap);
    assert(len > 0 && unsigned(len) < sizeof(row));
    traces.emplace_back(row + sizeof(prefix) - 1);
}
#include "TouchReplayTypes.inc"
struct Attempt { TouchReport report; uint64_t stamp; IOReturn rc; };
std::vector<Attempt> attempts;
struct InfinitiHidInput {
    Point last[contacts]{};
    unsigned previous = 0, touchReports = 0;
    IOWorkLoop loop;
    bool reportBuffer = true, capturingTouchTrace = false;
    InfinitiTouchTraceStats capturedTouchTrace;
    IOWorkLoop *getWorkLoop() { return &loop; }
    void touch(const uint32_t *, const uint32_t *, unsigned, unsigned, unsigned, uint64_t);
    void tracedTouch(const uint32_t *, const uint32_t *, unsigned, unsigned, unsigned, uint64_t, InfinitiTouchTraceStats *);
    IOReturn send(const void *, unsigned, uint64_t);
#include "TouchReplaySendArgs.inc"
    static IOReturn sendAction(OSObject *, void *arg, void *, void *, void *) {
        const auto &args = *static_cast<const SendArgs *>(arg);
        assert(args.size == sizeof(TouchReport));
        const int rc = nextFrame == failFrame + 1 ? -9 : kIOReturnSuccess;
        attempts.push_back({*static_cast<const TouchReport *>(args.bytes), args.timestamp, rc});
        nowTicks += sinkTicks;
        return rc;
    }
} device;
#include "TouchReplayMethods.inc"
''' + section(
    probe, 'struct TouchWireTrace {', '\nbool clocksOn(') + r'''
struct Object { unsigned id, kind, x, y; };
Packet packet(std::initializer_list<Object> objects) {
    Packet p{};
    p.head[1] = touchReport;
    for (const auto &o : objects) {
        auto *r = p.payload + p.length;
        r[0] = uint8_t(o.id | o.kind << 4);
        r[1] = uint8_t(o.x); r[2] = uint8_t(o.x >> 8);
        r[3] = uint8_t(o.y); r[4] = uint8_t(o.y >> 8);
        p.length += 5;
    }
    return p;
}
struct Replay {
    std::vector<Attempt> reports;
    std::vector<unsigned> masks;
    unsigned votes, epoch;
};
Replay replay(const std::vector<Packet> &input, bool traceOn, size_t fail = 9999, bool observeHid = true) {
    device = {};
    nextFrame = 0;
    failFrame = fail;
    frames = &input;
    nowTicks = startTicks;
    gTouchIrq.pendingTimestampAbs = startTicks - leadTicks;
    cpu = gpu = deliveredTouchEpoch = 0;
    attempts.clear(); published.clear(); traces.clear();
    touchTraceRemaining = traceOn ? kTouchTraceLimit : 0;
    touchSink = [](const auto *xs, const auto *ys, unsigned mask, unsigned x, unsigned y, uint64_t stamp) {
        device.touch(xs, ys, mask, x, y, stamp);
    };
    InfinitiTouchTraceSinkFn tracedSink = [](const auto *xs, const auto *ys, unsigned mask, unsigned x, unsigned y,
        uint64_t stamp, InfinitiTouchTraceStats *trace) {
        device.tracedTouch(xs, ys, mask, x, y, stamp, trace);
    };
    geni_spi spi{};
    IOMemoryMap gpio{};
    assert(pollTouch(spi, &gpio, maxX, maxY, nullptr, observeHid ? tracedSink : nullptr) == GENI_ERR_PROTO);
    assert(nextFrame == input.size() && cpu == gpu && !device.capturingTouchTrace);
    return {attempts, published, cpu, deliveredTouchEpoch};
}
void same(const Replay &a, const Replay &b) {
    assert(a.masks == b.masks && a.votes == b.votes && a.epoch == b.epoch);
    assert(a.reports.size() == b.reports.size());
    for (size_t i = 0; i < a.reports.size(); ++i) {
        const auto &p = a.reports[i], &q = b.reports[i];
        assert(p.stamp == q.stamp && p.rc == q.rc);
        assert(std::memcmp(&p.report, &q.report, sizeof(p.report)) == 0);
    }
}
void expect(const Attempt &a, size_t n, unsigned tips, unsigned lifts, int rc = 0) {
    assert(a.stamp == startTicks + stepTicks * n - leadTicks && a.rc == rc);
    assert(a.report.id == 3 && a.report.count == __builtin_popcount(tips | lifts));
    for (unsigned id = 0; id < contacts; ++id) {
        const unsigned bit = 1U << id;
        assert(a.report.finger[id][1] == id);
        assert(a.report.finger[id][0] == ((tips & bit) ? 3 : (lifts & bit) ? 2 : 0));
    }
}
int main() {
    const Object left{0, 1, 0, 123}, move{0, 1, 1, 123};
    const Object other{9, 1, maxX, maxY}, glove{9, 2, maxX, maxY}, lift{9, 0, 0, 0};
    auto shortFrame = packet({left});
    shortFrame.length = 4;
    const std::vector<Packet> staged{
        packet({left}), packet({move}), packet({other, move}), packet({move, glove}),
        packet({lift, move}), packet({move, lift}), packet({lift, glove}),
        packet({glove, lift}), packet({{10, 1, 1, 1}}), shortFrame,
        packet({{9, 1, maxX + 1, maxY}}), packet({})
    };
    const auto off = replay(staged, false, 4);
    assert(traces.empty());
    const auto on = replay(staged, true, 4);
    same(off, on);
    assert(on.masks == std::vector<unsigned>({1, 1, 513, 513, 1, 1, 512, 0, 0}));
    assert(on.votes == 5 && on.epoch == 5 && on.reports.size() == 7);
    expect(on.reports[0], 0, 1, 0);
    expect(on.reports[1], 1, 1, 0);
    expect(on.reports[2], 2, 513, 0);
    expect(on.reports[3], 4, 1, 512, -9);
    expect(on.reports[4], 5, 1, 512);
    expect(on.reports[5], 6, 512, 1);
    expect(on.reports[6], 11, 0, 512);
    assert(on.reports[0].report.finger[0][2] == 0 && on.reports[0].report.finger[0][3] == 0);
    assert(std::memcmp(on.reports[2].report.finger[9] + 2, on.reports[4].report.finger[9] + 2, 4) == 0);
    assert(traces.size() == 7);
    assert(traces[1].find("classes=0x20 repeats=0 active=2 add=1 drop=0 hid_tip=2 hid_up=0 hid_count=2 observed=1 attempted=1") != std::string::npos);
    assert(traces[2].find("classes=0x110 repeats=0 active=2 add=0 drop=0 hid_tip=0 hid_up=0 hid_count=0 observed=1 attempted=0") != std::string::npos);
    assert(traces[3].find("hid_tip=1 hid_up=1 hid_count=2 observed=1 attempted=1 rc=0xfffffff7") != std::string::npos);
    assert(traces[4].find("hid_tip=1 hid_up=1 hid_count=2 observed=1 attempted=1 rc=0 source=irq wait_ticks=3 read_ticks=5 sink_ticks=7") != std::string::npos);
    assert(traces[5].find("classes=0x101 repeats=1 active=1 add=1 drop=1") != std::string::npos);
    for (const auto &row : traces)
        for (const char *field : {" x=", " y=", " id=", " head=", " payload="})
            assert(row.find(field) == std::string::npos);
    same(off, replay(staged, true, 4, false));
    assert(traces[1].find("active=2 add=1 drop=0 hid_tip=0 hid_up=0 hid_count=0 observed=0 attempted=0") != std::string::npos);
    const Object palm{0, 6, left.x, left.y};
    const auto palmOnly = replay({packet({palm})}, true);
    assert(palmOnly.masks == std::vector<unsigned>({0, 0}));
    assert(palmOnly.votes == 0 && palmOnly.epoch == 0 && palmOnly.reports.empty());
    assert(traces[0].find("classes=0x1000000 repeats=0 active=0 add=0 drop=0 hid_tip=0") != std::string::npos);
    for (unsigned kind = 0; kind < 16; ++kind) {
        if (kind == 1 || kind == 2) continue;
        const Object inactive{9, kind, 65535, 65535};
        const auto release = replay({packet({left, other}), packet({left, inactive})}, false);
        assert(release.masks == std::vector<unsigned>({513, 1, 0}));
        assert(release.reports.size() == 3);
        expect(release.reports[0], 0, 513, 0);
        expect(release.reports[1], 1, 1, 512);
    }
    std::vector<Packet> churn;
    for (unsigned i = 0; i < kTouchTraceLimit + 16; ++i)
        churn.push_back(i % 2 ? packet({}) : packet({left}));
    const auto afterCap = replay(churn, true);
    assert(traces.size() == kTouchTraceLimit && touchTraceRemaining == 0);
    assert(afterCap.reports.size() == churn.size());
    same(afterCap, replay(churn, false));
    std::puts("PASS: contact replay, unchanged timing/votes, bounded coordinate-free traces");
}
'''

with tempfile.TemporaryDirectory(prefix='plk110-contact-replay-') as tmp:
    exe = Path(tmp) / 'test'
    subprocess.run([os.environ.get('CXX', 'clang++'), '-std=c++17', '-fsanitize=address,undefined', '-Wall', '-Werror',
                    '-fno-sanitize-recover=all',
                    '-I', str(PACKAGE), '-I', str(Path(__file__).resolve().parent / 'fixtures'), '-x', 'c++', '-', '-o', str(exe)], input=code, text=True, check=True)
    subprocess.run([exe], check=True, timeout=10)
