/* SPDX-License-Identifier: GPL-2.0-only */
/* sources: src/IrisVpu.c */
/* The VPU wrapper sequences against a register model: preset and interrupt unmask, the UC region and boot handshake (success, an
 * invalid region, a firmware that never answers), the doorbell, interrupt clear and watchdog, and the power-off register halves. */
#include "QcomIrisVpu.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

static uint32_t regs[0xf0000 / 4];
static int boot_reply;   /* the CTRL_STATUS the firmware reports after CTRL_INIT */
static unsigned delays;
static bool vpu4_model;
static uint32_t vpu4_idle_status;
static unsigned lpi_deny_aon, lpi_deny_cpu, lpi_deny_ctl;
struct wr_entry {uint32_t off, val;};
static struct wr_entry wr_log[256];
static unsigned wr_count;
static unsigned hw_cb_at, ctrl_cb_at;
static bool hw_cb_called, ctrl_cb_called;

static uint32_t rd(void *c, uint32_t o)
{
    (void)c;
    assert(o < sizeof regs && !(o & 3));
    if (o == 0xa004c && regs[0xa0048 / 4] && !vpu4_model) regs[o / 4] = (uint32_t)boot_reply;
    if (vpu4_model) {
        if (o == 0xa0010 && regs[0xa0048 / 4]) regs[o / 4] = (uint32_t)boot_reply;
        if (o == 0xe0004) {
            if (lpi_deny_aon) {--lpi_deny_aon; return 2u;}
            return 1u;
        }
        if (o == 0xb0060) {
            if (lpi_deny_cpu) {--lpi_deny_cpu; return 2u;}
            return 1u;
        }
        if (o == 0xe0030) {
            if (lpi_deny_ctl) {--lpi_deny_ctl; return 2u;}
            return 1u;
        }
        if (o == 0x1f004) return regs[0x1f000 / 4];
        if (o == 0x70) return vpu4_idle_status;
        return regs[o / 4];
    }
    if (o == 0xe0004 || o == 0xb0060) regs[o / 4] |= 1;   /* LPI handshakes done */
    if (o == 0x1f004) regs[o / 4] = regs[0x1f000 / 4] ? 3 : 0;   /* NoC reset acknowledges follow the request */
    if (o >= 0x70 && o < 0x80) regs[o / 4] = 0x400000;          /* pipes idle */
    return regs[o / 4];
}
static void wr(void *c, uint32_t o, uint32_t v)
{
    (void)c;
    assert(o < sizeof regs && !(o & 3));
    if (wr_count < sizeof wr_log / sizeof wr_log[0]) {
        wr_log[wr_count].off = o;
        wr_log[wr_count].val = v;
        ++wr_count;
    }
    regs[o / 4] = v;
}
static void delay(void *c, unsigned us) {(void)c; delays += us;}
static void on_hw_off(void *c) {(void)c; hw_cb_called = true; hw_cb_at = wr_count;}
static void on_ctrl_off(void *c) {(void)c; ctrl_cb_called = true; ctrl_cb_at = wr_count;}

static int find_wr(unsigned from, uint32_t off, uint32_t val)
{
    for (unsigned i = from; i < wr_count; ++i)
        if (wr_log[i].off == off && wr_log[i].val == val) return (int)i;
    return -1;
}
static bool wrote_reg(uint32_t off)
{
    for (unsigned i = 0; i < wr_count; ++i) if (wr_log[i].off == off) return true;
    return false;
}

static void test_vpu4(void)
{
    static const struct {uint32_t off, val;} presets[15] = {
        {0x0b0088u, 0x0u}, {0x013030u, 0x33332211u}, {0x013034u, 0x44444444u}, {0x013038u, 0x1001u}, {0x013040u, 0x0u},
        {0x013048u, 0xffffu}, {0x013430u, 0x33332211u}, {0x013434u, 0x44444444u}, {0x013438u, 0x1001u}, {0x013440u, 0x0u},
        {0x013448u, 0xffffu}, {0x013830u, 0x33332211u}, {0x013834u, 0x44444444u}, {0x013838u, 0x1010u}, {0x0a013cu, 0x99u},
    };
    struct qcom_iris_vpu_io io = {NULL, rd, wr, delay, 4, 0};
    vpu4_model = true;

    /* VPU4.0 boot: 15 presets, eFuse monitor read, WRAPPER_SPARE_0=1 before CTRL_INIT=1 */
    memset(regs, 0, sizeof regs);
    wr_count = 0;
    regs[0xb0008 / 4] = QCOM_IRIS_EFUSE_DISABLE_APV | QCOM_IRIS_EFUSE_DISABLE_VPP1;
    boot_reply = 1;
    uint32_t status = 0;
    assert(!qcom_iris_vpu_boot(&io, 0x30000000, 0x400000, 0x30400000, &status) && status == 1);
    for (unsigned i = 0; i < 15; ++i) assert(regs[presets[i].off / 4] == presets[i].val);
    assert(io.efuse_mask == (QCOM_IRIS_EFUSE_DISABLE_APV | QCOM_IRIS_EFUSE_DISABLE_VPP1));
    assert(regs[0x0b0078 / 4] == 1 && regs[0xa0048 / 4] == 1 && regs[0xa0148 / 4] == 1 && regs[0xa0168 / 4] == 0);
    const int spare_idx = find_wr(0, 0x0b0078, 1), init_idx = find_wr(0, 0xa0048, 1);
    assert(spare_idx >= 0 && init_idx > spare_idx && !wrote_reg(0xa0058));
    static const uint32_t errs[3] = {0x2u, 0x4u, 0x8u};
    for (unsigned i = 0; i < 3; ++i) {
        const uint32_t err = errs[i];
        memset(regs, 0, sizeof regs);
        wr_count = 0;
        boot_reply = (int)err;
        status = 0;
        assert(qcom_iris_vpu_boot(&io, 0x30000000, 0x400000, 0, &status) == -1 && status == err);
    }
    memset(regs, 0, sizeof regs);
    wr_count = 0;
    boot_reply = 0;
    delays = 0;
    status = 0;
    assert(qcom_iris_vpu_boot(&io, 0x30000000, 0x400000, 0, &status) == -2 && delays == 50000 && status == 0);

    /* VPU4.0 power-off (dual VPP + APV enabled, LPI retry + clear, SYNCRST pulse, 0x0e0010 |= 1 before ctrl cb) */
    memset(regs, 0, sizeof regs);
    wr_count = 0;
    hw_cb_called = ctrl_cb_called = false;
    regs[0xb0008 / 4] = 0;
    regs[0xb0080 / 4] = 2;
    regs[0xb0088 / 4] = 3;
    regs[0xe0010 / 4] = 0x10;
    vpu4_idle_status = 0x7103;
    lpi_deny_aon = 1; lpi_deny_cpu = 1; lpi_deny_ctl = 1;
    qcom_iris_vpu_power_off(&io, 2, on_hw_off, on_ctrl_off, NULL);
    assert(hw_cb_called && ctrl_cb_called);
    const int apv_lpi = find_wr(0, 0x0e0000, 1);
    const int apv_lpi_clr = find_wr((unsigned)apv_lpi + 1, 0x0e0000, 0);
    const int apv_noc = find_wr((unsigned)apv_lpi_clr + 1, 0x1f000, 0x080200);
    const int apv_sync_hi = find_wr((unsigned)apv_noc + 1, 0x1f008, 0x080200);
    const int apv_sync_lo = find_wr((unsigned)apv_sync_hi + 1, 0x1f008, 0);
    const int apv_noc_clr = find_wr((unsigned)apv_sync_lo + 1, 0x1f000, 0);
    assert(apv_lpi >= 0 && apv_lpi_clr > apv_lpi && apv_noc > apv_lpi_clr);
    assert(apv_sync_hi > apv_noc && apv_sync_lo == apv_sync_hi + 1 && apv_noc_clr == apv_sync_lo + 1);
    const int apv_rst3 = find_wr((unsigned)apv_noc_clr + 1, 0x0a0174, 3);
    const int apv_rst2 = find_wr((unsigned)apv_rst3 + 1, 0x0a0174, 2);
    const int apv_rst0 = find_wr((unsigned)apv_rst2 + 1, 0x0a0174, 0);
    assert(apv_rst3 > apv_noc_clr && apv_rst2 == apv_rst3 + 1 && apv_rst0 == apv_rst2 + 1);
    const int hw_lpi = find_wr((unsigned)apv_rst0 + 1, 0x0e0000, 1);
    const int hw_lpi_clr = find_wr((unsigned)hw_lpi + 1, 0x0e0000, 0);
    const int hw_noc = find_wr((unsigned)hw_lpi_clr + 1, 0x1f000, 0x70103);
    const int hw_sync_hi = find_wr((unsigned)hw_noc + 1, 0x1f008, 0x70103);
    const int hw_sync_lo = find_wr((unsigned)hw_sync_hi + 1, 0x1f008, 0);
    const int hw_noc_clr = find_wr((unsigned)hw_sync_lo + 1, 0x1f000, 0);
    assert(hw_lpi > apv_rst0 && hw_lpi_clr > hw_lpi && hw_noc > hw_lpi_clr);
    assert(hw_sync_hi > hw_noc && hw_sync_lo == hw_sync_hi + 1 && hw_noc_clr == hw_sync_lo + 1);
    const int ahb_rst3 = find_wr((unsigned)hw_noc_clr + 1, 0x0a0160, 3);
    const int ahb_rst2 = find_wr((unsigned)ahb_rst3 + 1, 0x0a0160, 2);
    const int ahb_rst0 = find_wr((unsigned)ahb_rst2 + 1, 0x0a0160, 0);
    assert(ahb_rst3 > hw_noc_clr && ahb_rst2 == ahb_rst3 + 1 && ahb_rst0 == ahb_rst2 + 1 && (unsigned)ahb_rst0 < hw_cb_at);
    const int x2rpmh = find_wr(hw_cb_at, 0xa0168, 3);
    const int ctl_lpi = find_wr((unsigned)x2rpmh, 0x0e002c, 1);
    const int ctl_lpi_clr = find_wr((unsigned)ctl_lpi + 1, 0x0e002c, 0);
    assert(x2rpmh >= (int)hw_cb_at && ctl_lpi > x2rpmh && ctl_lpi_clr > ctl_lpi && (unsigned)ctl_lpi_clr < ctrl_cb_at);
    assert(!wrote_reg(0xc0014) && !wrote_reg(0xc0018));
    const int post_sw = find_wr((unsigned)ctl_lpi_clr + 1, 0x0e0010, 0x11);
    assert(post_sw > ctl_lpi_clr && (unsigned)post_sw < ctrl_cb_at && regs[0x0e0010 / 4] == 0x11);

    /* VPU4.0 power-off (APV & VPP1 disabled: skips APV, single-VPP idle 0x7101 & NoC mask 0x50003) */
    memset(regs, 0, sizeof regs);
    wr_count = 0;
    regs[0xb0008 / 4] = QCOM_IRIS_EFUSE_DISABLE_APV | QCOM_IRIS_EFUSE_DISABLE_VPP1;
    regs[0xb0080 / 4] = 2;
    regs[0xb0088 / 4] = 1;
    vpu4_idle_status = 0x7101;
    lpi_deny_aon = lpi_deny_cpu = lpi_deny_ctl = 0;
    qcom_iris_vpu_power_off(&io, 2, NULL, NULL, NULL);
    assert(!wrote_reg(0x0a0174) && find_wr(0, 0x1f000, 0x080200) < 0);
    const int s_noc = find_wr(0, 0x1f000, 0x50003);
    const int s_sync = find_wr((unsigned)s_noc + 1, 0x1f008, 0x50003);
    assert(s_noc >= 0 && s_sync > s_noc && find_wr((unsigned)s_sync + 1, 0x1f008, 0) == s_sync + 1);
    assert(find_wr(0, 0x0a0160, 3) >= 0);
    assert(!wrote_reg(0xc0014) && !wrote_reg(0xc0018) && regs[0x0e0010 / 4] == 1);
    vpu4_model = false;
}

int main(void)
{
    struct qcom_iris_vpu_io io = {NULL, rd, wr, delay, 0, 0};
    regs[0xb0010 / 4] = 0xff;
    qcom_iris_vpu_preset(&io);
    assert(regs[0xb0010 / 4] == (0xffu & ~0xcu) && regs[0xb0088 / 4] == 0);

    uint32_t status = 0;
    boot_reply = 1;
    assert(!qcom_iris_vpu_boot(&io, 0x30000000, 0x400000, 0x30400000, &status) && status == 1);
    assert(regs[0xa0064 / 4] == 0x30000000 && regs[0xa0068 / 4] == 0x400000 && regs[0xa0054 / 4] == 0x30000000 && regs[0xa0050 / 4] == 1);
    assert(regs[0xa005c / 4] == 0x30400001 && regs[0xa0058 / 4] == 1 && regs[0xa0148 / 4] == 1 && regs[0xa0168 / 4] == 0);
    memset(regs, 0, sizeof regs);
    boot_reply = 0x4;
    assert(qcom_iris_vpu_boot(&io, 0x30000000, 0x400000, 0, &status) == -1);
    memset(regs, 0, sizeof regs);
    boot_reply = 0;
    delays = 0;
    assert(qcom_iris_vpu_boot(&io, 0x30000000, 0x400000, 0, &status) == -2 && delays == 50000);

    qcom_iris_vpu_raise(&io);
    assert(regs[0xa0150 / 4] == 1);
    regs[0xb000c / 4] = 1u << 2;
    assert(qcom_iris_vpu_clear(&io) == 1u << 2 && regs[0xa001c / 4] == 1 && !qcom_iris_vpu_watchdog(1u << 2));
    regs[0xb000c / 4] = 1u << 3;
    assert(qcom_iris_vpu_watchdog(qcom_iris_vpu_clear(&io)));
    regs[0xb000c / 4] = 1u << 9;   /* none of the bits of interest */
    assert(qcom_iris_vpu_clear(&io) == 0);

    regs[0xa004c / 4] = 1u << 30; regs[0xa0048 / 4] = 0; regs[0xc0010 / 4] = 1;
    assert(qcom_iris_vpu_pc_state(&io) == QcomIrisPcPrepare);
    regs[0xa004c / 4] = 0x100;
    assert(qcom_iris_vpu_pc_state(&io) == QcomIrisPcReady);

    regs[0xb0080 / 4] = 2;   /* hardware powered */
    regs[0xb0088 / 4] = 5;
    qcom_iris_vpu3_power_off_hardware(&io, 4);
    assert(regs[0xb0088 / 4] == 0 && regs[0x1f000 / 4] == 0 && regs[0xa0160 / 4] == 0);
    qcom_iris_vpu_power_off_controller(&io);
    assert(regs[0xa0168 / 4] == 3 && regs[0xb005c / 4] == 1 && regs[0xc0014 / 4] == 0 && regs[0xc0018 / 4] == 0);
    test_vpu4();
    printf("vpu: preset, boot, doorbell, interrupt clear, watchdog, power collapse checks, vpu3 & vpu4 power-off: ok\n");
    return 0;
}
