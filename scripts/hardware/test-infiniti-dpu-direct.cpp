// SPDX-License-Identifier: BSD-2-Clause-Patent
// Host unit tests for SM8850 (PLK110) DPU 13.0 direct scanout, SMMU bank/ASID selection,
// exact L2->L3 RO splash page tables, command-mode slot reuse safety, dynamic INTF/TEAR_INTR
// resolution, VBlank IRQ sleep/wake state machine, and cancelSwapsAfterTimeout rollback FSM.
// Build & run on host (with `unset SDKROOT`):
//   clang++ -std=c++17 -O1 -Wall -Wextra -Werror -fsanitize=address,undefined \
//       -I package scripts/hardware/test-infiniti-dpu-direct.cpp -o /tmp/test-infiniti-dpu-direct
#include "InfinitiDpuDirect.h"
#if __has_include(<NativeDpuBackend.h>)
#include <NativeDpuBackend.h>
#define HAVE_NATIVE_DPU_BACKEND_H 1
#endif
#if __has_include(<NativeAdrenoScanoutSync.h>)
#include <NativeAdrenoScanoutSync.h>
#define HAVE_NATIVE_ADRENO_SCANOUT_SYNC_H 1
#endif

#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <vector>

namespace {

// AArch64 4 KiB 3-level (L1->L2->L3, T0SZ=28, 64 GiB) page-table walker for verification.
struct WalkResult {
    bool valid = false;
    bool isBlock = false;
    uint64_t pa = 0ULL;
    uint64_t attrs = 0ULL;
};

WalkResult walkPt(const std::vector<uint64_t> &pt, uint64_t ptPa, uint64_t iova)
{
    WalkResult r{};
    const uint32_t l1Idx = static_cast<uint32_t>((iova >> 30) & 0x3FU);
    const uint32_t l2Idx = static_cast<uint32_t>((iova >> 21) & 0x1FFU);
    const uint32_t l3Idx = static_cast<uint32_t>((iova >> 12) & 0x1FFU);

    const uint64_t l1Desc = pt[static_cast<size_t>(INFINITI_DPU_PT_L1_PAGE) * 512U + l1Idx];
    if ((l1Desc & 0x1ULL) == 0ULL) return r;
    if ((l1Desc & 0x3ULL) == 0x1ULL) {
        r.valid = true;
        r.isBlock = true;
        r.pa = (l1Desc & 0x0000FFFFC0000000ULL) | (iova & 0x3FFFFFFFULL);
        r.attrs = l1Desc & ~0x0000FFFFFFFFF000ULL;
        return r;
    }
    const uint64_t l2Pa = l1Desc & 0x0000FFFFFFFFF000ULL;
    assert(l2Pa >= ptPa && (l2Pa - ptPa) % 0x1000ULL == 0ULL);
    const size_t l2Page = static_cast<size_t>((l2Pa - ptPa) / 0x1000ULL);
    assert(l2Page < infiniti_dpu_pt_total_pages());

    const uint64_t l2Desc = pt[l2Page * 512U + l2Idx];
    if ((l2Desc & 0x1ULL) == 0ULL) return r;
    if ((l2Desc & 0x3ULL) == 0x1ULL) {
        r.valid = true;
        r.isBlock = true;
        r.pa = (l2Desc & 0x0000FFFFFFE00000ULL) | (iova & 0x1FFFFFULL);
        r.attrs = l2Desc & ~0x0000FFFFFFFFF000ULL;
        return r;
    }
    const uint64_t l3Pa = l2Desc & 0x0000FFFFFFFFF000ULL;
    assert(l3Pa >= ptPa && (l3Pa - ptPa) % 0x1000ULL == 0ULL);
    const size_t l3Page = static_cast<size_t>((l3Pa - ptPa) / 0x1000ULL);
    assert(l3Page < infiniti_dpu_pt_total_pages());

    const uint64_t l3Desc = pt[l3Page * 512U + l3Idx];
    if ((l3Desc & 0x3ULL) != 0x3ULL) return r;
    r.valid = true;
    r.isBlock = false;
    r.pa = (l3Desc & 0x0000FFFFFFFFF000ULL) | (iova & 0xFFFULL);
    r.attrs = l3Desc & ~0x0000FFFFFFFFF000ULL;
    return r;
}

void testPickFreeBankPlk110Boot123()
{
    // Exact PLK110 boot123 apps_smmu geometry:
    // exids=0, smrg=122, cb=81, page=0x1000, cb_base=0x80000, smmu_size=0x100000.
    // Disabled CB reset value on PLK110 is SCTLR=0xe0 (M=0), NOT 0x0!
    constexpr uint32_t nsmr = 122U;
    constexpr uint32_t ncb  = 81U;
    uint32_t smrs[128]{};
    uint32_t s2crs[128]{};
    uint32_t sctlrs[128]{};
    uint64_t ttbr0s[128]{};

    for (uint32_t b = 0U; b < ncb; ++b) {
        sctlrs[b] = 0xE0U;
        ttbr0s[b] = 0ULL;
    }
    // UFS bank 0 active
    smrs[0]   = 0x80000100U;
    s2crs[0]  = 0x0U;
    sctlrs[0] = 0x1027U;
    ttbr0s[0] = 0x0001000080000000ULL;

    // UEFI Display slot=3 -> bank=3 (sctlr=0xe0, ttbr0=0)
    smrs[3]   = 0x80020800U;
    s2crs[3]  = 0x3U;
    sctlrs[3] = 0xE0U;
    ttbr0s[3] = 0ULL;

    // Verify UEFI display SMR lookup
    uint32_t smrIdx = ~0U, oldS2cr = 0U;
    const uint32_t dispBank = infiniti_dpu_find_smr_bank(smrs, s2crs, nsmr, ncb, false,
                                                         INFINITI_DPU_SMMU_SID, &smrIdx, &oldS2cr);
    assert(dispBank == 3U && smrIdx == 3U && oldS2cr == 0x3U);

    // Must pick bank=79 (skipping bank=80 reserved for InfinitiVideoProbe, accepting sctlr=0xe0)
    uint32_t picked = infiniti_dpu_pick_free_bank(smrs, s2crs, nsmr, sctlrs, ttbr0s, ncb,
                                                  false, 0x80000U, 0x1000U, INFINITI_DPU_SMMU_SIZE);
    assert(picked == 79U);

    // If bank=79 has a dormant pre-configured page table (SCTLR=0xe0, M=0, but TTBR0 != 0),
    // must skip bank=79 and pick bank=78.
    ttbr0s[79] = 0x0000000090000000ULL;
    picked = infiniti_dpu_pick_free_bank(smrs, s2crs, nsmr, sctlrs, ttbr0s, ncb,
                                         false, 0x80000U, 0x1000U, INFINITI_DPU_SMMU_SIZE);
    assert(picked == 78U);

    // If bank=78 is enabled (SCTLR.M == 1), skip to 77.
    sctlrs[78] = 0x1027U;
    picked = infiniti_dpu_pick_free_bank(smrs, s2crs, nsmr, sctlrs, ttbr0s, ncb,
                                         false, 0x80000U, 0x1000U, INFINITI_DPU_SMMU_SIZE);
    assert(picked == 77U);

    // If bank=77 is referenced by an S2CR (even if M=0 and TTBR0=0), skip to 76.
    smrs[10]  = 0x80001234U;
    s2crs[10] = 77U;
    picked = infiniti_dpu_pick_free_bank(smrs, s2crs, nsmr, sctlrs, ttbr0s, ncb,
                                         false, 0x80000U, 0x1000U, INFINITI_DPU_SMMU_SIZE);
    assert(picked == 76U);

    // If bank=76 reads 0xFFFFFFFF (dead MMIO), (0xFFFFFFFF & 1) == 1 -> skip to 75.
    sctlrs[76] = 0xFFFFFFFFU;
    picked = infiniti_dpu_pick_free_bank(smrs, s2crs, nsmr, sctlrs, ttbr0s, ncb,
                                         false, 0x80000U, 0x1000U, INFINITI_DPU_SMMU_SIZE);
    assert(picked == 75U);

    // EXIDS=true mode uses S2CR[10] as valid bit.
    uint32_t exSmrs[16]{}, exS2crs[16]{};
    exSmrs[0]  = 0x0800U;
    exS2crs[0] = (1U << 10) | 75U;
    exSmrs[1]  = 0x1234U;
    exS2crs[1] = (1U << 10) | 77U;
    picked = infiniti_dpu_pick_free_bank(exSmrs, exS2crs, 16U, sctlrs, ttbr0s, ncb,
                                         true, 0x80000U, 0x1000U, INFINITI_DPU_SMMU_SIZE);
    assert(picked == 74U);

    // If ALL unused banks 1..79 carry non-zero reset/stale TTBR0 while SCTLR.M == 0
    // (real PLK110 SM8850 QSMMU-v500 behavior), Pass 2 falls back to highest unreferenced
    // disabled bank (79), matching InfinitiVideoProbe and InfinitiUsbXdci.
    uint32_t staleSctlrs[128]{};
    uint64_t staleTtbr0s[128]{};
    for (uint32_t b = 0U; b < ncb; ++b) {
        staleSctlrs[b] = 0xE0U;
        staleTtbr0s[b] = 0x0000DEAD00001000ULL + (static_cast<uint64_t>(b) << 12);
    }
    staleSctlrs[0] = 0x1027U;
    staleTtbr0s[3] = 0ULL; // bank 3 is referenced by smrs[3]/s2crs[3]
    picked = infiniti_dpu_pick_free_bank(smrs, s2crs, nsmr, staleSctlrs, staleTtbr0s, ncb,
                                         false, 0x80000U, 0x1000U, INFINITI_DPU_SMMU_SIZE);
    assert(picked == 79U);

    // Bank 0 must never be picked even if all banks 1..ncb-2 are busy.
    for (uint32_t b = 1U; b <= ncb - 2U; ++b) {
        sctlrs[b] = 0x1U;
    }
    sctlrs[0] = 0xE0U;
    ttbr0s[0] = 0ULL;
    picked = infiniti_dpu_pick_free_bank(exSmrs, exS2crs, 16U, sctlrs, ttbr0s, ncb,
                                         true, 0x80000U, 0x1000U, INFINITI_DPU_SMMU_SIZE);
    assert(picked == ~0U);

    // Null / invalid arguments rejected cleanly.
    assert(infiniti_dpu_pick_free_bank(smrs, s2crs, nsmr, sctlrs, nullptr, ncb,
                                       false, 0x80000U, 0x1000U, INFINITI_DPU_SMMU_SIZE) == ~0U);
    assert(infiniti_dpu_pick_free_bank(smrs, s2crs, nsmr, sctlrs, ttbr0s, 2U,
                                       false, 0x80000U, 0x1000U, INFINITI_DPU_SMMU_SIZE) == ~0U);
}

void testDynamicAsidAllocation()
{
    uint64_t ttbr0s[128]{};
    uint64_t ttbr1s[128]{};

    // Preferred 0x2D returned when free.
    assert(infiniti_dpu_pick_free_asid(ttbr0s, ttbr1s, 81U, INFINITI_DPU_SMMU_ASID) == 0x2DU);

    // Collision in TTBR0_HI[31:16] -> advances to 0x2E.
    ttbr0s[5] = (static_cast<uint64_t>(0x002DU) << 48) | 0x80001000ULL;
    assert(infiniti_dpu_pick_free_asid(ttbr0s, ttbr1s, 81U, INFINITI_DPU_SMMU_ASID) == 0x2EU);

    // Collision in TTBR1_HI[31:16] -> advances to 0x2F.
    ttbr1s[12] = (static_cast<uint64_t>(0x002EU) << 48) | 0x90002000ULL;
    assert(infiniti_dpu_pick_free_asid(ttbr0s, ttbr1s, 81U, INFINITI_DPU_SMMU_ASID) == 0x2FU);

    // Low-byte alias with a 16-bit ASID (0x012F) -> avoids 0x2F for 8-bit safety, picks 0x30.
    ttbr0s[20] = (static_cast<uint64_t>(0x012FU) << 48) | 0xA0003000ULL;
    assert(infiniti_dpu_pick_free_asid(ttbr0s, ttbr1s, 81U, INFINITI_DPU_SMMU_ASID) == 0x30U);

    // Wraparound across 0xFF -> 0x01 (must never return 0).
    std::memset(ttbr0s, 0, sizeof(ttbr0s));
    std::memset(ttbr1s, 0, sizeof(ttbr1s));
    ttbr0s[0] = (static_cast<uint64_t>(0xFFU) << 48);
    assert(infiniti_dpu_pick_free_asid(ttbr0s, ttbr1s, 81U, 0xFFU) == 0x01U);

    // Exhaust all 255 8-bit ASIDs across 128 banks (TTBR0 + TTBR1 = 256 slots) -> spills to 0x0101.
    for (uint32_t b = 0U; b < 128U; ++b) {
        const uint16_t a0 = static_cast<uint16_t>(b * 2U + 1U);
        const uint16_t a1 = static_cast<uint16_t>(b * 2U + 2U);
        ttbr0s[b] = (static_cast<uint64_t>(a0) << 48);
        ttbr1s[b] = (static_cast<uint64_t>(a1 <= 255U ? a1 : 0x0100U) << 48);
    }
    // 1..255 plus 0x0100 are all taken -> must pick 0x0101!
    assert(infiniti_dpu_pick_free_asid(ttbr0s, ttbr1s, 128U, 0x2DU) == 0x0101U);
}

void testExactSplashL3RoPageTables()
{
    const uint32_t totalPages = infiniti_dpu_pt_total_pages();
    assert(totalPages == 3U + 64U + INFINITI_DPU_PANEL_MAX_L3_PAGES);
    std::vector<uint64_t> pt(static_cast<size_t>(totalPages) * 512U, 0xDEADBEEFULL);

    // Case 1: Real PLK110 UEFI splash: panel_pa=0xFC800000, 1272x2772x4 = 14,103,936 B (3444 pages, 7 L3 tables).
    constexpr uint32_t plkPanelPa = 0xFC800000U;
    constexpr uint64_t plkPanelBytes = 5088ULL * 2772ULL;
    constexpr uint64_t ptPa = 0x120000000ULL;
    constexpr uint64_t paLimit = 1ULL << 36;
    assert(infiniti_dpu_pt_init_tables(pt.data(), ptPa, plkPanelPa, plkPanelBytes, paLimit));

    // L1[3] MUST be a table descriptor (0b11), NEVER a 1 GiB block (0b01)!
    const uint64_t l1Splash = pt[static_cast<size_t>(INFINITI_DPU_PT_L1_PAGE) * 512U + (plkPanelPa >> 30)];
    assert((l1Splash & 0x3ULL) == 0x3ULL);

    // Every page inside [0xFC800000, 0xFC800000 + 3444*4096) maps identically with RO AP=11.
    const uint64_t expectedPages = (plkPanelBytes + 0xFFFULL) >> 12;
    assert(expectedPages == 3444ULL);
    for (uint64_t p = 0ULL; p < expectedPages; ++p) {
        const uint64_t addr = static_cast<uint64_t>(plkPanelPa) + (p << 12);
        const WalkResult w = walkPt(pt, ptPa, addr);
        assert(w.valid && !w.isBlock && w.pa == addr);
        assert(w.attrs == INFINITI_DPU_PTE_L3_RO_ATTR);
        assert(((w.attrs >> 6) & 3ULL) == 3ULL); // AP=11 (RO any EL)
    }

    // Pages strictly outside [panel_pa, panel_end) MUST be unmapped (zero exposure of kernel RAM)!
    const uint64_t panelEnd = static_cast<uint64_t>(plkPanelPa) + (expectedPages << 12);
    assert(!walkPt(pt, ptPa, 0xC0000000ULL).valid);
    assert(!walkPt(pt, ptPa, plkPanelPa - 0x1000ULL).valid);
    assert(!walkPt(pt, ptPa, panelEnd).valid);
    assert(!walkPt(pt, ptPa, panelEnd + 0x1000ULL).valid);
    assert(!walkPt(pt, ptPa, 0xFFFFF000ULL).valid);

    // Case 2: Cross-2 MiB L2 boundary with non-2 MiB-aligned panel_pa.
    // 0xFC9FE000 sits 2 pages before the 2 MiB boundary at 0xFCA00000.
    // Mapping 5 pages spans L2[484] l3[510..511] AND L2[485] l3[0..2].
    constexpr uint32_t crossPa = 0xFC9FE000U;
    constexpr uint64_t crossBytes = 5ULL * 0x1000ULL - 123ULL; // rounds up to 5 pages
    assert(infiniti_dpu_pt_init_tables(pt.data(), ptPa, crossPa, crossBytes, paLimit));
    assert(!walkPt(pt, ptPa, crossPa - 0x1000ULL).valid);
    for (uint64_t p = 0ULL; p < 5ULL; ++p) {
        const uint64_t addr = static_cast<uint64_t>(crossPa) + (p << 12);
        const WalkResult w = walkPt(pt, ptPa, addr);
        assert(w.valid && !w.isBlock && w.pa == addr && w.attrs == INFINITI_DPU_PTE_L3_RO_ATTR);
    }
    assert(!walkPt(pt, ptPa, crossPa + 5ULL * 0x1000ULL).valid);

    // Case 3: Swap slots map/remap without clobbering splash L2/L3 tables.
    uint64_t slotPages[4] = {0x200000000ULL, 0x200001000ULL, 0x200002000ULL, 0x200003000ULL};
    for (unsigned s = 0U; s < INFINITI_DPU_SLOT_COUNT; ++s) {
        const uint32_t iova = infiniti_dpu_pt_map_slot(pt.data(), s, slotPages, 4U, paLimit);
        assert(iova == INFINITI_DPU_SLOT_BASE + s * INFINITI_DPU_SLOT_BYTES);
        for (unsigned i = 0U; i < 4U; ++i) {
            const WalkResult w = walkPt(pt, ptPa, iova + i * 0x1000ULL);
            assert(w.valid && !w.isBlock && w.pa == slotPages[i] && w.attrs == INFINITI_DPU_PTE_L3_RO_ATTR);
        }
        assert(!walkPt(pt, ptPa, iova + 4ULL * 0x1000ULL).valid);
    }
    // Remap slot 0 with 2 pages -> pages 2..3 must be cleared to unmapped.
    assert(infiniti_dpu_pt_map_slot(pt.data(), 0U, slotPages, 2U, paLimit) == INFINITI_DPU_SLOT_BASE);
    assert(walkPt(pt, ptPa, INFINITI_DPU_SLOT_BASE + 0x1000ULL).valid);
    assert(!walkPt(pt, ptPa, INFINITI_DPU_SLOT_BASE + 0x2000ULL).valid);
    // Splash mapping still completely intact after all 4 swap slots mapped.
    for (uint64_t p = 0ULL; p < 5ULL; ++p) {
        const uint64_t addr = static_cast<uint64_t>(crossPa) + (p << 12);
        assert(walkPt(pt, ptPa, addr).pa == addr);
    }

    // Case 4: Strict boundary rejections.
    assert(!infiniti_dpu_pt_init_tables(pt.data(), ptPa, 0x80000000U, 0x1000ULL, paLimit)); // overlaps slot L1
    assert(!infiniti_dpu_pt_init_tables(pt.data(), ptPa, 0x3FFFF000U, 0x2000ULL, paLimit)); // crosses 1 GiB L1
    assert(!infiniti_dpu_pt_init_tables(pt.data(), ptPa, 0xFFFFF000U, 0x2000ULL, paLimit)); // exceeds 4 GiB IOVA
    assert(!infiniti_dpu_pt_init_tables(pt.data(), ptPa, 0xFC800000U,
                                        (static_cast<uint64_t>(INFINITI_DPU_PANEL_MAX_L3_PAGES) * 2ULL + 1ULL) << 20,
                                        paLimit));                                          // exceeds max L3 tables
    assert(!infiniti_dpu_pt_init_tables(pt.data(), ptPa, 0xFC801000U,
                                        static_cast<uint64_t>(INFINITI_DPU_PANEL_MAX_L3_PAGES) << 21,
                                        paLimit));                                          // unaligned spans max+1 L3
    assert(!infiniti_dpu_pt_init_tables(pt.data(), ptPa, 0xFC800100U, 0x1000ULL, paLimit)); // unaligned panel_pa
    assert(!infiniti_dpu_pt_init_tables(pt.data(), ptPa, 0xFC800000U, 0ULL, paLimit));      // zero bytes
    assert(!infiniti_dpu_pt_init_tables(pt.data(), paLimit - 0x1000ULL, plkPanelPa, plkPanelBytes, paLimit)); // pt overflow
}

void testDynamicIntfAndMdssIntrClassification()
{
    uint32_t idx = 0U, ioff = 0U, tear = 0U, other = 0U;

    // INTF1
    infiniti_dpu_resolve_tear_intf(1, INFINITI_DPU_INTF1_BASE, &idx, &ioff, &tear, &other);
    assert(idx == 1U && ioff == 0x18F000U && tear == 0x18F800U && other == 0x190800U);

    // INTF2
    infiniti_dpu_resolve_tear_intf(2, 0x190000U, &idx, &ioff, &tear, &other);
    assert(idx == 2U && ioff == 0x190000U && tear == 0x190800U && other == 0x18F800U);

    // Unprobed (-1) or non-DSI index falls back to INTF1
    infiniti_dpu_resolve_tear_intf(-1, 0U, &idx, &ioff, &tear, &other);
    assert(idx == 1U && ioff == 0x18F000U && tear == 0x18F800U && other == 0x190800U);
    infiniti_dpu_resolve_tear_intf(0, 0x18E000U, &idx, &ioff, &tear, &other);
    assert(idx == 1U && ioff == 0x18F000U && tear == 0x18F800U && other == 0x190800U);

    // MDSS_HW_INTR_STATUS blocking vs benign residual bits
    assert(!infiniti_dpu_mdss_intr_is_blocking(0U));
    assert(infiniti_dpu_mdss_intr_is_blocking(INFINITI_DPU_MDSS_HW_INTR_MDP));
    assert(infiniti_dpu_mdss_intr_is_blocking(INFINITI_DPU_MDSS_HW_INTR_DSI0));
    assert(infiniti_dpu_mdss_intr_is_blocking(INFINITI_DPU_MDSS_HW_INTR_DSI1));
    assert(infiniti_dpu_mdss_intr_is_blocking(0xFFFFFFFFU));
    // Non-MDP/non-DSI residual bits (e.g. DP0/DP1/reserved) are non-blocking (logged + guarded by storm breaker)
    assert(!infiniti_dpu_mdss_intr_is_blocking(1U << 12));
    assert(!infiniti_dpu_mdss_intr_is_blocking(0xFFFF0000U));
}

void testCommandModeSlotReuseSafety()
{
    constexpr uint32_t slot0 = INFINITI_DPU_SLOT_BASE;
    constexpr uint32_t slot1 = INFINITI_DPU_SLOT_BASE + INFINITI_DPU_SLOT_BYTES;
    constexpr uint32_t panel = 0xFC800000U;

    // 1. Shadow SRC0_ADDR still points to slot0 -> busy
    uint32_t srcs[2] = {slot0, slot0};
    uint32_t curs[2] = {panel, panel};
    assert(infiniti_dpu_slot_hw_busy(slot0, srcs, curs, 2U, false, false, true, 10U, 20U));

    // 2. SRC0_ADDR moved to slot1, CTL_FLUSH cleared, frame advanced, BUT pipe 1 CUR_SRC0_ADDR
    //    is STILL scanning slot0 (exact base or mid-slot DMA pointer) -> MUST remain busy!
    srcs[0] = slot1; srcs[1] = slot1;
    curs[0] = slot1; curs[1] = slot0;
    assert(infiniti_dpu_slot_hw_busy(slot0, srcs, curs, 2U, false, true, true, 10U, 11U));
    curs[1] = slot0 + 0x100000U; // mid-slot address
    assert(infiniti_dpu_slot_hw_busy(slot0, srcs, curs, 2U, false, true, true, 10U, 11U));

    // 3. Both pipes' CUR_SRC0_ADDR moved to slot1, but CTL_FLUSH still pending on retiring slot0 -> busy!
    curs[0] = slot1; curs[1] = slot1;
    assert(infiniti_dpu_slot_hw_busy(slot0, srcs, curs, 2U, true, true, true, 10U, 10U));

    // 4. Command-mode burst closure: even after CTL_FLUSH clears AND both pipes' CUR_SRC0_ADDR
    //    switch to slot1, if INTF_MDP_FRAMES has not yet advanced past retire_fc (cur_fc == retire_fc),
    //    slot0 MUST remain busy until the command-mode burst closes!
    assert(infiniti_dpu_slot_hw_busy(slot0, srcs, curs, 2U, false, true, true, 10U, 10U));

    // 4b. Once INTF_MDP_FRAMES advances (cur_fc != retire_fc, including 32-bit wraparound)
    //     AND CTL_FLUSH is clear AND both pipes' SRC0/CUR_SRC0 have left slot0 -> safe to reuse slot0!
    assert(!infiniti_dpu_slot_hw_busy(slot0, srcs, curs, 2U, false, true, true, 10U, 11U));
    assert(!infiniti_dpu_slot_hw_busy(slot0, srcs, curs, 2U, false, true, true, 0xFFFFFFFFU, 0U));
    // Without INTF frame counter (has_intf_fc == false), CTL_FLUSH clear + CUR_SRC0 left -> free.
    assert(!infiniti_dpu_slot_hw_busy(slot0, srcs, curs, 2U, false, true, false, 10U, 10U));

    // 5. Fallback when CUR_SRC0_ADDR is unreadable (0 or 0xFFFFFFFF):
    //    even after CTL_FLUSH clears, must wait until INTF_FRAME_COUNT advances!
    curs[0] = 0U; curs[1] = 0U;
    assert(infiniti_dpu_slot_hw_busy(slot0, srcs, curs, 2U, false, true, true, 42U, 42U));
    assert(!infiniti_dpu_slot_hw_busy(slot0, srcs, curs, 2U, false, true, true, 42U, 43U));
    curs[0] = 0xFFFFFFFFU; curs[1] = 0xFFFFFFFFU;
    assert(infiniti_dpu_slot_hw_busy(slot0, srcs, curs, 2U, false, true, true, 42U, 42U));
    assert(!infiniti_dpu_slot_hw_busy(slot0, srcs, curs, 2U, false, true, true, 42U, 43U));
}

void testVsyncSleepStateMachineAndStats()
{
    bool nextSleep = false;

    // Unattached -> always NOOP
    assert(infiniti_dpu_vsync_sleep_transition(false, true, false, 4U, false, true, &nextSleep) == INFINITI_DPU_SLEEP_OP_NOOP);
    assert(!nextSleep);

    // Attached + awake -> sleep -> SLEEP, nextSleep=true
    assert(infiniti_dpu_vsync_sleep_transition(true, true, false, 4U, false, true, &nextSleep) == INFINITI_DPU_SLEEP_OP_SLEEP);
    assert(nextSleep);

    // Duplicate sleep -> idempotent NOOP
    assert(infiniti_dpu_vsync_sleep_transition(true, true, false, 4U, true, true, &nextSleep) == INFINITI_DPU_SLEEP_OP_NOOP);
    assert(nextSleep);

    // Wake from sleep when enabled & healthy -> WAKE, nextSleep=false
    assert(infiniti_dpu_vsync_sleep_transition(true, true, false, 4U, true, false, &nextSleep) == INFINITI_DPU_SLEEP_OP_WAKE);
    assert(!nextSleep);

    // Duplicate wake when already awake (e.g. boot setPowerState(1)) -> idempotent NOOP!
    assert(infiniti_dpu_vsync_sleep_transition(true, true, false, 4U, false, false, &nextSleep) == INFINITI_DPU_SLEEP_OP_NOOP);
    assert(!nextSleep);

    // Wake when storm tripped -> NOOP (must NOT re-enable!), clears sleeping flag
    assert(infiniti_dpu_vsync_sleep_transition(true, true, true, 4U, true, false, &nextSleep) == INFINITI_DPU_SLEEP_OP_NOOP);
    assert(!nextSleep);

    // Wake when stopped/disabled -> NOOP, clears sleeping flag
    assert(infiniti_dpu_vsync_sleep_transition(true, false, false, 4U, true, false, &nextSleep) == INFINITI_DPU_SLEEP_OP_NOOP);
    assert(!nextSleep);

    // Verify stats across sleep/wake gap + storm breaker
    InfinitiDpuVsyncStats st{};
    infiniti_dpu_vsync_stats_init(&st, INFINITI_DPU_VSYNC_MODE_RD_PTR, 4U);
    constexpr uint64_t hz = 19200000ULL;
    constexpr uint64_t frameTicks = 160000ULL; // 8333.33 us (120 Hz)
    assert(infiniti_dpu_vsync_stats_step(&st, INFINITI_DPU_TEAR_IRQ_RD_PTR, 1000000ULL, 1000000ULL, hz, 1U, 10U) ==
           INFINITI_DPU_VSYNC_ACT_VBLANK);
    assert(infiniti_dpu_vsync_stats_step(&st, INFINITI_DPU_TEAR_IRQ_RD_PTR, 1000000ULL + frameTicks,
                                         1000000ULL + frameTicks, hz, 2U, 10U) == INFINITI_DPU_VSYNC_ACT_VBLANK);
    assert(st.dt_samples == 1U && st.dt_last_us == 8333U && st.dt_max_us == 8333U);

    // Simulate 10 seconds screen-off sleep, then wake: stats_on_wake prevents 10s spike in dt_max_us.
    infiniti_dpu_vsync_stats_on_wake(&st);
    assert(infiniti_dpu_vsync_stats_step(&st, INFINITI_DPU_TEAR_IRQ_RD_PTR, 1000000ULL + 10ULL * hz,
                                         1000000ULL + 10ULL * hz, hz, 3U, 10U) == INFINITI_DPU_VSYNC_ACT_VBLANK);
    assert(st.dt_samples == 1U && st.dt_max_us == 8333U);
    assert(infiniti_dpu_vsync_stats_step(&st, INFINITI_DPU_TEAR_IRQ_RD_PTR, 1000000ULL + 10ULL * hz + frameTicks,
                                         1000000ULL + 10ULL * hz + frameTicks, hz, 4U, 10U) == INFINITI_DPU_VSYNC_ACT_VBLANK);
    assert(st.dt_samples == 2U && st.dt_last_us == 8333U && st.dt_max_us == 8333U);

    // Spurious streak reaches storm_limit (4) -> trips storm and halts further events.
    assert(infiniti_dpu_vsync_stats_step(&st, 0U, 0ULL, 0ULL, hz, 4U, 10U) == INFINITI_DPU_VSYNC_ACT_SPURIOUS);
    assert(infiniti_dpu_vsync_stats_step(&st, 0U, 0ULL, 0ULL, hz, 4U, 10U) == INFINITI_DPU_VSYNC_ACT_SPURIOUS);
    assert(infiniti_dpu_vsync_stats_step(&st, 0U, 0ULL, 0ULL, hz, 4U, 10U) == INFINITI_DPU_VSYNC_ACT_SPURIOUS);
    assert(infiniti_dpu_vsync_stats_step(&st, 0U, 0ULL, 0ULL, hz, 4U, 10U) == INFINITI_DPU_VSYNC_ACT_STORM);
    assert(st.storm_tripped == 1U);
    assert(infiniti_dpu_vsync_stats_step(&st, INFINITI_DPU_TEAR_IRQ_RD_PTR, 2000000ULL + 10ULL * hz,
                                         2000000ULL + 10ULL * hz, hz, 5U, 10U) == INFINITI_DPU_VSYNC_ACT_NONE);
}

void testTimeoutRollbackBootRetiringMaskFsm()
{
    // Faithfully exercise NativeLegacyDisplay's bootRetiringMask + cancelSwapsAfterTimeout +
    // directSlot command-mode CUR_SRC0_ADDR eviction guard.
    struct MockSlot {
        int surfaceId = 0;
        uint32_t iova = 0U;
        uint64_t used = 0ULL;
    };
    struct MockDpuDisplay {
        MockSlot slots[4]{};
        uint64_t clock = 0ULL;
        int shownSlot = -1, pendingSlot = -1, stagedSlot = -1;
        uint32_t bootRetiringMask = 0U;
        bool directOn = true, directBoot = true;

        // Simulated DPU hardware registers
        uint32_t srcAddr = 0xFC800000U;
        uint32_t curAddr = 0xFC800000U;
        bool flushPending = false;
        uint32_t frameCount = 100U;
        uint32_t retireFc[4]{};
        bool retireValid[4]{};

        bool iovaInUse(uint32_t iova) const {
            if (!iova) return false;
            int idx = (iova >= INFINITI_DPU_SLOT_BASE)
                          ? static_cast<int>((iova - INFINITI_DPU_SLOT_BASE) / INFINITI_DPU_SLOT_BYTES)
                          : -1;
            bool ret = (idx >= 0 && idx < 4) ? retireValid[idx] : false;
            uint32_t rfc = (idx >= 0 && idx < 4) ? retireFc[idx] : 0U;
            return infiniti_dpu_slot_hw_busy(iova, &srcAddr, &curAddr, 1U, flushPending, ret, true, rfc, frameCount);
        }

        void hwFlip(uint32_t iova) {
            if (srcAddr != iova && srcAddr >= INFINITI_DPU_SLOT_BASE) {
                int prev = static_cast<int>((srcAddr - INFINITI_DPU_SLOT_BASE) / INFINITI_DPU_SLOT_BYTES);
                if (prev >= 0 && prev < 4) {
                    retireFc[prev] = frameCount;
                    retireValid[prev] = true;
                }
            }
            srcAddr = iova;
            flushPending = true;
        }

        void directToBoot() {
            if (!directOn || directBoot) return;
            if (shownSlot >= 0) bootRetiringMask |= (1U << shownSlot);
            if (pendingSlot >= 0) bootRetiringMask |= (1U << pendingSlot);
            hwFlip(0xFC800000U);
            directBoot = true;
            shownSlot = -1;
        }

        void cancelSwapsAfterTimeout() {
            if (directOn) {
                if (shownSlot >= 0) bootRetiringMask |= (1U << shownSlot);
                if (pendingSlot >= 0) bootRetiringMask |= (1U << pendingSlot);
                directToBoot();
            }
            pendingSlot = -1;
            stagedSlot = -1;
        }

        int directSlot(int surfId) {
            ++clock;
            for (unsigned k = 0U; k < 4U; ++k) {
                if (slots[k].surfaceId == surfId) {
                    slots[k].used = clock;
                    return static_cast<int>(k);
                }
            }
            int pick = -1;
            for (unsigned k = 0U; k < 4U; ++k) {
                const bool hwBusy = slots[k].iova && iovaInUse(slots[k].iova);
                if ((bootRetiringMask & (1U << k)) && !flushPending && !hwBusy) {
                    bootRetiringMask &= ~(1U << k);
                }
                if (static_cast<int>(k) == shownSlot || static_cast<int>(k) == pendingSlot ||
                    static_cast<int>(k) == stagedSlot || (bootRetiringMask & (1U << k)) || hwBusy) {
                    continue;
                }
                if (pick < 0 || !slots[k].surfaceId || (slots[pick].surfaceId && slots[k].used < slots[pick].used)) {
                    pick = static_cast<int>(k);
                }
            }
            if (pick < 0) return -1;
            const uint32_t iova = INFINITI_DPU_SLOT_BASE + static_cast<uint32_t>(pick) * INFINITI_DPU_SLOT_BYTES;
            assert(!iovaInUse(iova)); // Hard safety invariant: never overwrite an active slot's L3 PTEs!
            slots[pick] = {surfId, iova, clock};
            return pick;
        }
    } d;

    // Show surface 1 in s0, then flip surface 2 in s1 (in-flight latch).
    const int s0 = d.directSlot(1);
    assert(s0 >= 0 && s0 < 4);
    d.hwFlip(d.slots[s0].iova);
    d.directBoot = false;
    d.curAddr = d.slots[s0].iova;
    d.flushPending = false;
    d.shownSlot = s0;

    const int s1 = d.directSlot(2);
    assert(s1 >= 0 && s1 < 4 && s1 != s0);
    d.hwFlip(d.slots[s1].iova);
    d.pendingSlot = s1;

    // Timeout hits while shownSlot=s0 (curAddr still s0) AND pendingSlot=s1 (armed)!
    d.cancelSwapsAfterTimeout();
    assert(d.directBoot && d.shownSlot == -1 && d.pendingSlot == -1);
    assert(d.srcAddr == 0xFC800000U && d.flushPending);
    assert(d.bootRetiringMask == ((1U << s0) | (1U << s1)));

    // Immediate new surfaces 3 & 4 MUST land in the remaining 2 slots — NEVER evicting s0 or s1!
    const int s2 = d.directSlot(3);
    const int s3 = d.directSlot(4);
    assert(s2 >= 0 && s2 < 4 && s2 != s0 && s2 != s1);
    assert(s3 >= 0 && s3 < 4 && s3 != s0 && s3 != s1 && s3 != s2);
    // Surface 5 cannot evict s0 or s1 while flushPending/curAddr is still on s0 -> safely returns -1.
    d.shownSlot = s2;
    d.pendingSlot = s3;
    assert(d.directSlot(5) == -1);

    // Even if CTL_FLUSH clears, while INTF_MDP_FRAMES has not advanced past retireFc (100),
    // BOTH s0 (CUR_SRC0_ADDR == s0) AND s1 (cur_fc == retireFc[s1]) stay protected!
    d.flushPending = false;
    d.curAddr = d.slots[s0].iova;
    assert(d.directSlot(5) == -1);
    assert((d.bootRetiringMask & (1U << s0)) != 0U);
    assert((d.bootRetiringMask & (1U << s1)) != 0U);

    // Once INTF_MDP_FRAMES advances past retireFc[s1], s1 drains cleanly while s0 remains
    // protected because CUR_SRC0_ADDR is still scanning s0!
    d.frameCount++;
    assert(d.directSlot(5) == s1);
    assert((d.bootRetiringMask & (1U << s0)) != 0U);
    assert((d.bootRetiringMask & (1U << s1)) == 0U);

    // Once hardware advances CUR_SRC0_ADDR to panel_pa, s0 drains cleanly and can be reused.
    d.curAddr = 0xFC800000U;
    d.shownSlot = s2;
    d.pendingSlot = s3;
    d.stagedSlot = s1;
    assert(d.directSlot(6) == s0);
    assert(d.bootRetiringMask == 0U);
}

void testPipeAndCtlMatch()
{
    InfinitiDpuPipeSample samples[INFINITI_DPU_SSPP_COUNT]{};
    // Split dual-pipe 1272x2772 (2x 636px strips on vig0 + vig1)
    samples[0] = {0xFC800000U, 0xFC800000U, 5088U, (2772U << 16) | 636U, 0U, (2772U << 16) | 636U, 0x1U};
    samples[1] = {0xFC800000U, 0xFC800000U, 5088U, (2772U << 16) | 636U, 636U, (2772U << 16) | 636U, 0x1U};
    InfinitiDpuMatchedPipes matched{};
    assert(infiniti_dpu_match_pipes(samples, 0xFC800000U, 1272U, 2772U, 5088U, &matched));
    assert(matched.count == 2U && matched.pipe_flush_mask == 0x3U && matched.fetch_active_mask == ((1U << 16) | (1U << 17)));

    InfinitiDpuCtlSample ctls[INFINITI_DPU_CTL_COUNT]{};
    ctls[2].intf_active = (1U << 1);
    ctls[2].fetch_active = matched.fetch_active_mask;
    assert(infiniti_dpu_pick_active_ctl(ctls, matched.fetch_active_mask, 1) == 2);
}

void testAutorefSleepPauseAndRestore()
{
    // PLK110 nominal command-mode state: timing_en=0, te_en=0x9, autoref=0x80000001
    assert(infiniti_dpu_autoref_should_pause(true, false, 0U, 0x9U, 0x80000001U) == true);
    // Double sleep must be idempotent (no second pause)
    assert(infiniti_dpu_autoref_should_pause(true, true, 0U, 0x9U, 0x80000001U) == false);
    // Boot-arg disabled (dpu-sleep-autoref=0) -> never pause
    assert(infiniti_dpu_autoref_should_pause(false, false, 0U, 0x9U, 0x80000001U) == false);
    // Video-mode panel (timing_en != 0) -> strictly refuse pause
    assert(infiniti_dpu_autoref_should_pause(true, false, 1U, 0x9U, 0x80000001U) == false);
    // TE disabled or bus-error 0xFFFFFFFF -> strictly refuse pause
    assert(infiniti_dpu_autoref_should_pause(true, false, 0U, 0U, 0x80000001U) == false);
    assert(infiniti_dpu_autoref_should_pause(true, false, 0U, 0xFFFFFFFFU, 0x80000001U) == false);
    // Already disabled or bus-error autoref -> refuse pause
    assert(infiniti_dpu_autoref_should_pause(true, false, 0U, 0x9U, 0U) == false);
    assert(infiniti_dpu_autoref_should_pause(true, false, 0U, 0x9U, 0x00000001U) == false);
    assert(infiniti_dpu_autoref_should_pause(true, false, 0U, 0x9U, 0xFFFFFFFFU) == false);

    // Restore preserves exact saved value (including non-1 frame divider if configured)
    assert(infiniti_dpu_autoref_restore_value(0x80000001U) == 0x80000001U);
    assert(infiniti_dpu_autoref_restore_value(0x80000002U) == 0x80000002U);
    // Corrupt/zero/disabled saved values fall back safely to 0x80000001 (120 Hz enable)
    assert(infiniti_dpu_autoref_restore_value(0U) == INFINITI_DPU_TEAR_AUTOREF_DEFAULT);
    assert(infiniti_dpu_autoref_restore_value(0x00000001U) == INFINITI_DPU_TEAR_AUTOREF_DEFAULT);
    assert(infiniti_dpu_autoref_restore_value(0xFFFFFFFFU) == INFINITI_DPU_TEAR_AUTOREF_DEFAULT);

    // Command-mode wake kickoff decision: only kick CTL_START when flush didn't self-latch
    assert(infiniti_dpu_autoref_need_wake_kick(true, true, 0x3U, false, false) == true);
    assert(infiniti_dpu_autoref_need_wake_kick(true, true, 0x3U, false, true) == false);
    assert(infiniti_dpu_autoref_need_wake_kick(true, true, 0x3U, true, false) == false);
    assert(infiniti_dpu_autoref_need_wake_kick(false, true, 0x3U, false, false) == false);
    assert(infiniti_dpu_autoref_need_wake_kick(true, false, 0x3U, false, false) == false);
    assert(infiniti_dpu_autoref_need_wake_kick(true, true, 0U, false, false) == false);
}

void testDisplayPowerEventSleepWakeFsm()
{
    // Truth table: awake only when BOTH request_power_change (+0x1c10) and IOKit PM are awake.
    assert(infiniti_display_should_sleep(true, true) == false);
    assert(infiniti_display_should_sleep(false, true) == true);
    assert(infiniti_display_should_sleep(true, false) == true);
    assert(infiniti_display_should_sleep(false, false) == true);

    // End-to-end simulation of NativeLegacyDisplay powerEventFired + setPowerState + kickOnce safety net.
    struct MockDisplayPm {
        uint32_t legacyPowered = 1U;
        bool pmPowerOff = false;
        bool displaySleepState = false;
        bool dpuSleeping = false;
        bool vsyncArmed = true;
        bool vsyncWanted = true;
        unsigned sleepCalls = 0U;
        unsigned wakeCalls = 0U;
        unsigned frameWakeCalls = 0U;

        void armVsync() {
            if (displaySleepState || !vsyncWanted) return;
            vsyncArmed = true;
        }
        void applyDisplaySleep(bool sleeping, bool fromFrame) {
            if (sleeping) {
                if (!displaySleepState) {
                    displaySleepState = true;
                    vsyncArmed = false;
                }
                if (!dpuSleeping) {
                    dpuSleeping = true;
                    sleepCalls++;
                }
                return;
            }
            const bool wasSleeping = displaySleepState || dpuSleeping;
            displaySleepState = false;
            if (dpuSleeping) {
                dpuSleeping = false;
                wakeCalls++;
            }
            if (wasSleeping) {
                armVsync();
                if (fromFrame) frameWakeCalls++;
            }
        }
        void onRequestPowerChange(uint32_t powerState) {
            legacyPowered = powerState;
            applyDisplaySleep(infiniti_display_should_sleep(legacyPowered != 0U, !pmPowerOff), false);
        }
        void onSetPowerState(unsigned long ordinal) {
            if (ordinal == 0UL) {
                pmPowerOff = true;
                applyDisplaySleep(true, false);
            } else {
                pmPowerOff = false;
                if (!infiniti_display_should_sleep(legacyPowered != 0U, true)) {
                    applyDisplaySleep(false, false);
                }
            }
        }
        void onKickOnce(bool hasSurface) {
            if (!hasSurface) return; // Blank swap must never spuriously wake display
            if (displaySleepState || dpuSleeping) {
                pmPowerOff = false;
                applyDisplaySleep(false, true);
            }
        }
    } d;

    // 1. Boot state: powered=1, awake, vsync armed.
    d.onRequestPowerChange(1U);
    assert(!d.displaySleepState && !d.dpuSleeping && d.vsyncArmed && d.sleepCalls == 0U && d.wakeCalls == 0U);

    // 2. Lock screen: blank swap followed 2ms later by request_power_change(0).
    d.onKickOnce(false);
    d.onRequestPowerChange(0U);
    assert(d.displaySleepState && d.dpuSleeping && !d.vsyncArmed && d.sleepCalls == 1U);

    // 3. Subsequent blank swap while asleep must keep display sleeping and vsync disarmed.
    d.onKickOnce(false);
    d.armVsync();
    assert(d.displaySleepState && d.dpuSleeping && !d.vsyncArmed);

    // 4. System sleep (PM 0) + dark wake (PM 1 while legacyPowered==0) must NOT wake display!
    d.onSetPowerState(0UL);
    assert(d.displaySleepState && d.dpuSleeping && d.sleepCalls == 1U);
    d.onSetPowerState(1UL);
    assert(d.displaySleepState && d.dpuSleeping && !d.vsyncArmed && d.wakeCalls == 0U);

    // 5. Normal power-button wake: request_power_change(1) wakes immediately and re-arms vsync.
    d.onRequestPowerChange(1U);
    assert(!d.displaySleepState && !d.dpuSleeping && d.vsyncArmed && d.wakeCalls == 1U && d.frameWakeCalls == 0U);

    // 6. Safety net: if a real non-blank frame arrives while asleep (missed/reordered wake), force wake!
    d.onRequestPowerChange(0U);
    d.onSetPowerState(0UL);
    assert(d.displaySleepState && d.dpuSleeping && d.sleepCalls == 2U);
    d.onKickOnce(true);
    assert(!d.displaySleepState && !d.dpuSleeping && !d.pmPowerOff && d.vsyncArmed);
    assert(d.wakeCalls == 2U && d.frameWakeCalls == 1U);
}

void testHwVsyncDirectWatchdogAndBlankDrainFsm()
{
    // 1. Direct-driven TE VSync: dedup + EMA period + lazy coalesced 2.5x watchdog + storm fallback.
    constexpr uint64_t kNominal = 160000ULL; // 120 Hz at 19.2 MHz (8.333 ms)
    constexpr uint64_t kWatchdog = (kNominal * 5ULL) / 2ULL; // 20.833 ms
    struct MockDirectVsync {
        uint64_t lastCount = 0ULL;
        uint64_t lastAbs = 0ULL;
        uint64_t lastWorkloop = 0ULL;
        uint64_t lastSoftAbs = 0ULL;
        uint64_t periodEma = 0ULL;
        uint64_t vsyncNext = 0ULL;
        uint64_t lastNotifyAbs = 0ULL;
        uint64_t lastNotifyPeriod = 0ULL;
        uint32_t notifyCalls = 0U;
        uint32_t watchdogHits = 0U;
        uint32_t coalescedArms = 0U;
        uint32_t criticalArms = 0U;
        bool directEnabled = true;
        bool irqActive = true;
        bool storm = false;
        bool sleeping = false;
        bool vsyncWanted = true;
        bool vsyncArmed = false;
        bool watchdogArmed = false;

        bool directOnline() const { return directEnabled && !storm && irqActive; }

        void armVsync(uint64_t now) {
            if (sleeping || vsyncArmed || !vsyncWanted) return;
            vsyncArmed = true;
            const bool direct = directOnline();
            watchdogArmed = direct;
            vsyncNext = now + (direct ? kWatchdog : kNominal);
            if (direct) ++coalescedArms;
            else ++criticalArms;
        }
        void onHwVsync(uint64_t count, uint64_t absNow, uint64_t nowWorkloop) {
            if (storm) {
                irqActive = false;
                if (vsyncWanted && !sleeping) {
                    vsyncArmed = false;
                    lastWorkloop = 0ULL;
                    armVsync(nowWorkloop);
                }
                return;
            }
            if (!count || !absNow || count == lastCount) return;
            lastCount = count;
            if (sleeping) { lastAbs = 0ULL; lastWorkloop = 0ULL; return; }
            if (lastAbs && absNow > lastAbs) {
                const uint64_t dt = absNow - lastAbs;
                if (dt >= (kNominal * 3ULL) / 4ULL && dt <= (kNominal * 5ULL) / 4ULL) {
                    const uint64_t prev = periodEma ? periodEma : kNominal;
                    periodEma = (prev * 7ULL + dt + 4ULL) / 8ULL;
                }
            }
            lastAbs = absNow;
            if (directEnabled && vsyncWanted) {
                const uint64_t period = periodEma ? periodEma : kNominal;
                if (!lastSoftAbs || (absNow > lastSoftAbs && absNow - lastSoftAbs >= period / 2)) {
                    lastNotifyAbs = absNow;
                    lastNotifyPeriod = period;
                    ++notifyCalls;
                    lastSoftAbs = 0ULL;
                }
                lastWorkloop = nowWorkloop;
                if (!vsyncArmed || !watchdogArmed) {
                    vsyncNext = nowWorkloop + kWatchdog;
                    vsyncArmed = true;
                    watchdogArmed = true;
                    ++coalescedArms;
                }
            }
        }
        void onTimerTick(uint64_t now) {
            vsyncArmed = false;
            if (sleeping || !vsyncWanted) return;
            const bool watchdog = watchdogArmed;
            watchdogArmed = false;
            if (watchdog && directOnline()) {
                if (lastWorkloop && now >= lastWorkloop && (now - lastWorkloop) < kWatchdog) {
                    vsyncNext = lastWorkloop + kWatchdog;
                    if (vsyncNext <= now) vsyncNext = now + kWatchdog;
                    vsyncArmed = true;
                    watchdogArmed = true;
                    ++coalescedArms;
                    return;
                }
                ++watchdogHits;
            }
            if (watchdog) vsyncNext = now;
            lastSoftAbs = now;
            lastNotifyAbs = now;
            lastNotifyPeriod = kNominal;
            ++notifyCalls;
            vsyncNext += kNominal;
            if (vsyncNext <= now) vsyncNext = now + kNominal;
            vsyncArmed = true;
            ++criticalArms;
        }
    } v;

    // Duplicate TE count must be deduplicated cleanly; first TE arms coalesced watchdog once.
    v.onHwVsync(1ULL, 1000000ULL, 1000200ULL);
    v.onHwVsync(1ULL, 1000000ULL, 1000300ULL);
    assert(v.notifyCalls == 1U && v.lastNotifyAbs == 1000000ULL && v.lastNotifyPeriod == kNominal);
    assert(v.vsyncArmed && v.vsyncNext == 1000200ULL + kWatchdog);
    assert(v.coalescedArms == 1U && v.criticalArms == 0U);

    // Consecutive 120Hz TE interrupts do NOT reprogram the watchdog timer (0 extra coalesced/critical arms).
    v.onHwVsync(2ULL, 1160160ULL, 1160360ULL);
    assert(v.notifyCalls == 2U && v.periodEma == (kNominal * 7ULL + 160160ULL + 4ULL) / 8ULL);
    assert(v.coalescedArms == 1U && v.criticalArms == 0U);
    // When the lazy coalesced watchdog fires while TE is healthy (< kWatchdog), no false hit occurs.
    v.onTimerTick(1000200ULL + kWatchdog);
    assert(v.watchdogHits == 0U && v.notifyCalls == 2U && v.vsyncNext == 1160360ULL + kWatchdog);
    assert(v.coalescedArms == 2U && v.criticalArms == 0U);
    const uint64_t emaBeforeOutlier = v.periodEma;
    v.onHwVsync(3ULL, 1160160ULL + 3ULL * kNominal, 1160360ULL + 3ULL * kNominal);
    assert(v.periodEma == emaBeforeOutlier);

    // A lost TE stream falls back once, then ticks at the advertised 120 Hz.
    v.onTimerTick(2200000ULL);
    assert(v.watchdogHits == 1U && v.notifyCalls == 4U && v.vsyncNext == 2200000ULL + kNominal);
    assert(v.criticalArms == 1U && !v.watchdogArmed);
    v.onTimerTick(v.vsyncNext);
    assert(v.watchdogHits == 1U && v.notifyCalls == 5U && v.vsyncNext == 2200000ULL + 2U * kNominal);
    assert(v.criticalArms == 2U && !v.watchdogArmed);

    // Delayed TE restores IRQ watchdog scheduling without a duplicate notification.
    v.onHwVsync(4ULL, 2359000ULL, 2360200ULL);
    assert(v.notifyCalls == 5U && v.lastNotifyAbs == 2360000ULL);
    assert(v.watchdogArmed && v.vsyncNext == 2360200ULL + kWatchdog);
    v.onHwVsync(5ULL, 2519000ULL, 2519200ULL);
    assert(v.notifyCalls == 6U && v.lastNotifyAbs == 2519000ULL);
    assert(v.watchdogArmed && v.vsyncNext == 2360200ULL + kWatchdog);

    // Storm trips -> seamlessly drops back to zero-leeway 8.33 ms software timer cadence.
    v.storm = true;
    v.onHwVsync(6ULL, 2600000ULL, 2600100ULL);
    assert(!v.directOnline() && v.vsyncArmed && v.vsyncNext == 2600100ULL + kNominal && v.criticalArms == 3U);
    v.onTimerTick(v.vsyncNext);
    assert(v.watchdogHits == 1U && v.lastNotifyPeriod == kNominal && v.vsyncNext == 2600100ULL + 2U * kNominal &&
           v.criticalArms == 4U);

    // 1b. Display-wait fence threshold FSM: never triggers at 0 us (!fenceSince); triggers once at >= 3500 us.
    struct MockFenceWaitHint {
        uint64_t fenceSinceUs = 0ULL;
        bool notified = false;
        uint32_t hints = 0U;
        void poll(uint64_t nowUs, bool ready) {
            if (ready) {
                if (fenceSinceUs && nowUs >= fenceSinceUs) {
                    const uint64_t us = nowUs - fenceSinceUs;
                    if (us >= 3500ULL && !notified) { notified = true; ++hints; }
                }
                fenceSinceUs = 0ULL;
                return;
            }
            if (!fenceSinceUs) { fenceSinceUs = nowUs; notified = false; }
            if (nowUs - fenceSinceUs >= 3500ULL && !notified) { notified = true; ++hints; }
        }
    } fw;
    // Normal pipelined 120Hz frame: 0 us miss -> ready at 2800 us -> 0 displayWait hints.
    fw.poll(10000ULL, false);
    fw.poll(12800ULL, true);
    assert(fw.hints == 0U);
    // Slow frame in poll mode: 0 us -> 3400 us (0) -> 3600 us (1) -> 5000 us (still 1) -> ready at 6000 us (still 1).
    fw.poll(20000ULL, false);
    fw.poll(23400ULL, false);
    assert(fw.hints == 0U);
    fw.poll(23600ULL, false);
    fw.poll(25000ULL, false);
    fw.poll(26000ULL, true);
    assert(fw.hints == 1U);
    // Slow frame in IRQ-watch mode: 0 us miss -> IRQ wakes ready at 4500 us -> triggers 1 hint.
    fw.poll(30000ULL, false);
    assert(fw.hints == 1U);
    fw.poll(34500ULL, true);
    assert(fw.hints == 2U);

    // 2. Blank swap TE-edge drain clears bootRetiringMask before ScanReturn check (0 overlap).
    uint32_t bootRetiringMask = 1U << 2;
    uint32_t teCount = 50U;
    bool flushPending = true;
    uint32_t curAddr = INFINITI_DPU_SLOT_BASE + 2U * INFINITI_DPU_SLOT_BYTES;
    const uint32_t srcAddr = 0xFC800000U;
    const uint32_t slot2Iova = INFINITI_DPU_SLOT_BASE + 2U * INFINITI_DPU_SLOT_BYTES;
    const uint32_t te0 = teCount;
    bool drained = false;
    for (unsigned step = 0U; step < 4U; ++step) {
        if (step == 2U) {
            teCount = 51U; // 1 TE edge arrived
            flushPending = false;
            curAddr = 0xFC800000U; // DPU13 now scanning black panel_pa
        }
        const bool teDone = (teCount != te0);
        if (teDone && !flushPending &&
            !infiniti_dpu_slot_hw_busy(slot2Iova, &srcAddr, &curAddr, 1U, flushPending, true, true, 100U, 101U)) {
            bootRetiringMask &= ~(1U << 2);
            drained = true;
            break;
        }
    }
    assert(drained && bootRetiringMask == 0U);
}

void testLatchTickPrevBusyAndRelbufGuardFsm()
{
    constexpr uint32_t slot0 = INFINITI_DPU_SLOT_BASE;
    constexpr uint32_t slot1 = INFINITI_DPU_SLOT_BASE + INFINITI_DPU_SLOT_BYTES;
    uint32_t srcs[2] = {slot1, slot1};
    uint32_t curs[2] = {slot1, slot1};

    // 1. latchTick prevBusy (require_fc_when_cur_valid=false) vs SMMU PTE reuse (true):
    //    - When CUR_SRC0_ADDR on all pipes is readable and has left slot0, latchTick confirms
    //      immediately even while cur_fc == retire_fc (preventing 120Hz -> 60Hz halving), while
    //      SMMU reuse still waits for cur_fc != retire_fc AND slotRetireValid stays preserved.
    //    - If ANY pipe's CUR_SRC0_ADDR still points into slot0, latchTick stays pending=true.
    //    - If ANY pipe's CUR_SRC0_ADDR is unreadable (0 or 0xFFFFFFFF), latchTick falls back
    //      to waiting for cur_fc != retire_fc when has_intf_fc is true (and immediately returns
    //      false when has_intf_fc is false, e.g. command-mode without auto-refresh).
    bool slotRetireValid = true;
    auto evalLatchPending = [&](bool faulted, int shownSlot, int pendingSlot, uint32_t shownIova,
                                bool flushPending, bool hasFc, uint32_t retireFc, uint32_t curFc) {
        bool prevBusy = false;
        if (!faulted && shownSlot >= 0 && shownSlot != pendingSlot && shownIova != 0U) {
            prevBusy = infiniti_dpu_slot_hw_busy_ex(shownIova, srcs, curs, 2U, flushPending,
                                                    slotRetireValid, hasFc, retireFc, curFc, false);
            if (!prevBusy && slotRetireValid && (!hasFc || curFc != retireFc)) {
                slotRetireValid = false;
            }
        }
        return !faulted && (flushPending || prevBusy);
    };

    // Case 1a: CTL_FLUSH cleared and both pipes moved to slot1, cur_fc == retire_fc ->
    //          latchTick immediately confirms (false), while SMMU reuse still blocks (true)
    //          and slotRetireValid MUST NOT be cleared!
    slotRetireValid = true;
    assert(!evalLatchPending(false, 0, 1, slot0, false, true, 50U, 50U));
    assert(slotRetireValid);
    assert(infiniti_dpu_slot_hw_busy(slot0, srcs, curs, 2U, false, slotRetireValid, true, 50U, 50U));
    // Once cur_fc advances, both latch and SMMU reuse release cleanly and clear slotRetireValid.
    assert(!evalLatchPending(false, 0, 1, slot0, false, true, 50U, 51U));
    assert(!slotRetireValid);
    assert(!infiniti_dpu_slot_hw_busy(slot0, srcs, curs, 2U, false, slotRetireValid, true, 50U, 51U));

    // Case 1b: Either pipe's CUR_SRC0_ADDR still inside slot0 -> latchTick holds pending=true
    //          even if cur_fc has already advanced.
    slotRetireValid = true;
    curs[0] = slot1; curs[1] = slot0;
    assert(evalLatchPending(false, 0, 1, slot0, false, true, 50U, 51U));
    curs[1] = slot0 + 0x100000U; // mid-slot DMA pointer
    assert(evalLatchPending(false, 0, 1, slot0, false, true, 50U, 51U));
    curs[0] = slot0; curs[1] = slot1;
    assert(evalLatchPending(false, 0, 1, slot0, false, true, 50U, 51U));

    // Case 1c: Unreadable CUR_SRC0_ADDR (0 or 0xFFFFFFFF on either/both pipes) -> falls back
    //          to waiting for cur_fc != retire_fc when has_intf_fc is true; does NOT stall when
    //          has_intf_fc is false (command-mode without auto-refresh).
    slotRetireValid = true;
    curs[0] = 0U; curs[1] = 0U;
    assert(evalLatchPending(false, 0, 1, slot0, false, true, 50U, 50U));
    assert(!evalLatchPending(false, 0, 1, slot0, false, true, 50U, 51U));
    slotRetireValid = true;
    curs[0] = 0xFFFFFFFFU; curs[1] = 0xFFFFFFFFU;
    assert(evalLatchPending(false, 0, 1, slot0, false, true, 50U, 50U));
    assert(!evalLatchPending(false, 0, 1, slot0, false, true, 50U, 51U));
    slotRetireValid = true;
    curs[0] = slot1; curs[1] = 0U; // mixed readable + unreadable -> all_cur_valid == false
    assert(evalLatchPending(false, 0, 1, slot0, false, true, 50U, 50U));
    assert(!evalLatchPending(false, 0, 1, slot0, false, true, 50U, 51U));
    slotRetireValid = true;
    curs[0] = slot1; curs[1] = 0xFFFFFFFFU;
    assert(evalLatchPending(false, 0, 1, slot0, false, true, 50U, 50U));
    // Command mode without autoref (has_intf_fc == false): no 50 ms stall even with unreadable CUR_SRC0_ADDR.
    assert(!evalLatchPending(false, 0, 1, slot0, false, false, 50U, 50U));
    assert(!slotRetireValid);
    // Null cur_addrs / zero pipe_count -> all_cur_valid == false fallback.
    assert(infiniti_dpu_slot_hw_busy_ex(slot0, srcs, nullptr, 2U, false, true, true, 50U, 50U, false));
    assert(!infiniti_dpu_slot_hw_busy_ex(slot0, srcs, nullptr, 2U, false, true, true, 50U, 51U, false));
    assert(infiniti_dpu_slot_hw_busy_ex(slot0, nullptr, curs, 0U, false, true, true, 50U, 50U, false));

    // Case 1d: Same-surface resubmission (shownSlot == pendingSlot): prevBusy MUST be false.
    srcs[0] = slot0; srcs[1] = slot0;
    curs[0] = slot0; curs[1] = slot0;
    slotRetireValid = false;
    assert(!evalLatchPending(false, 0, 0, slot0, false, true, 50U, 50U));
    assert(evalLatchPending(false, 0, 0, slot0, true, true, 50U, 50U));

    // Case 1e: Full truth table for infiniti_dpu_intf_fc_active().
    bool useMdp = true;
    // Video mode: timing_en != 0 && != 0xFFFFFFFF -> true, use_mdp=false
    assert(infiniti_dpu_intf_fc_active(1U, 0U, 0U, &useMdp) && !useMdp);
    useMdp = true;
    assert(infiniti_dpu_intf_fc_active(1U, 0x80000000U, 0x80000001U, &useMdp) && !useMdp);
    // Abnormal timing_en (0xFFFFFFFF) -> false, use_mdp=false
    useMdp = true;
    assert(!infiniti_dpu_intf_fc_active(0xFFFFFFFFU, 0x80000000U, 0x80000001U, &useMdp) && !useMdp);
    // Command mode with auto-refresh enabled via tear_autoref bit 31 -> true, use_mdp=true
    useMdp = false;
    assert(infiniti_dpu_intf_fc_active(0U, 0U, INFINITI_DPU_TEAR_AUTOREF_DEFAULT, &useMdp) && useMdp);
    // Command mode with auto-refresh enabled via intf_cfg bit 31 -> true, use_mdp=true
    useMdp = false;
    assert(infiniti_dpu_intf_fc_active(0U, (1U << 31), 0U, &useMdp) && useMdp);
    // Command mode with both bit 31 set -> true, use_mdp=true
    useMdp = false;
    assert(infiniti_dpu_intf_fc_active(0U, (1U << 31), INFINITI_DPU_TEAR_AUTOREF_DEFAULT, &useMdp) && useMdp);
    // Command mode without auto-refresh -> false, use_mdp=false
    useMdp = true;
    assert(!infiniti_dpu_intf_fc_active(0U, 0U, 0U, &useMdp) && !useMdp);
    useMdp = true;
    assert(!infiniti_dpu_intf_fc_active(0U, 0x00000100U, 0x00000001U, &useMdp) && !useMdp);
    // Command mode with abnormal MMIO (0xFFFFFFFF in tear_autoref or intf_cfg) -> false, use_mdp=false
    useMdp = true;
    assert(!infiniti_dpu_intf_fc_active(0U, 0U, 0xFFFFFFFFU, &useMdp) && !useMdp);
    useMdp = true;
    assert(!infiniti_dpu_intf_fc_active(0U, (1U << 31), 0xFFFFFFFFU, &useMdp) && !useMdp);
    useMdp = true;
    assert(!infiniti_dpu_intf_fc_active(0U, 0xFFFFFFFFU, 0U, &useMdp) && !useMdp);
    useMdp = true;
    assert(!infiniti_dpu_intf_fc_active(0U, 0xFFFFFFFFU, INFINITI_DPU_TEAR_AUTOREF_DEFAULT, &useMdp) && !useMdp);
    // Null output pointer safe
    assert(infiniti_dpu_intf_fc_active(1U, 0U, 0U, nullptr));
    assert(infiniti_dpu_intf_fc_active(0U, 0U, INFINITI_DPU_TEAR_AUTOREF_DEFAULT, nullptr));
    assert(!infiniti_dpu_intf_fc_active(0U, 0U, 0U, nullptr));

    // 2. relbufinfo dispatch guard: never fabricate timestamp on timeout/fault/early-retire/drop/null swap.
    struct MockRelbuf {
        bool fbRelbufEnabled = true;
        bool gpuRetired = false;
        uint64_t pendingSwapAbsTime = 0ULL;
        uint32_t dispatchCount = 0U;
        uint32_t lastSwapId = 0U;
        uint64_t lastTs = 0ULL;

        bool collectCompletion(uint32_t swapId, bool hasSwap, uint32_t dropped) {
            const uint64_t ts = pendingSwapAbsTime;
            pendingSwapAbsTime = 0ULL;
            if (!hasSwap || dropped != 0U || gpuRetired) return false;
            if (fbRelbufEnabled && swapId != 0U && ts != 0ULL) {
                ++dispatchCount;
                lastSwapId = swapId;
                lastTs = ts;
                return true;
            }
            return false;
        }
    } r;

    // Confirmed latch: dispatches once and zeroes pendingSwapAbsTime so a second call cannot reuse it.
    r.pendingSwapAbsTime = 123456ULL;
    assert(r.collectCompletion(7U, true, 0U));
    assert(r.dispatchCount == 1U && r.lastSwapId == 7U && r.lastTs == 123456ULL && r.pendingSwapAbsTime == 0ULL);
    assert(!r.collectCompletion(8U, true, 0U));
    assert(r.dispatchCount == 1U);

    // Timeout / fault / early-retire (confirmedTime == 0): never fabricates timestamp.
    r.pendingSwapAbsTime = 0ULL;
    assert(!r.collectCompletion(9U, true, 0U));
    // Dropped swap (drop_reasons != 0): refused AND clears pendingSwapAbsTime.
    r.pendingSwapAbsTime = 999999ULL;
    assert(!r.collectCompletion(10U, true, 1U));
    assert(r.pendingSwapAbsTime == 0ULL);
    // Null current swap: refused AND clears pendingSwapAbsTime.
    r.pendingSwapAbsTime = 888888ULL;
    assert(!r.collectCompletion(11U, false, 0U));
    assert(r.pendingSwapAbsTime == 0ULL);
    // gpuRetired set: refused AND clears pendingSwapAbsTime.
    r.gpuRetired = true;
    r.pendingSwapAbsTime = 777777ULL;
    assert(!r.collectCompletion(12U, true, 0U));
    assert(r.pendingSwapAbsTime == 0ULL && r.dispatchCount == 1U);
}

void testScanoutSyncLeavesMetaAndRetirePack()
{
    // 1. Packed 64-bit atomic slot retire state & generation ABA protection.
    uint64_t st = infiniti_dpu_retire_pack(7U, true, true, 0xFFFFFFFEU);
    assert(infiniti_dpu_retire_gen(st) == 7U);
    assert(infiniti_dpu_retire_is_valid(st));
    assert(infiniti_dpu_retire_has_fc(st));
    assert(infiniti_dpu_retire_frame(st) == 0xFFFFFFFEU);

    // Concurrent flip-away bumps gen 7 -> 8; stale CAS expecting gen 7 MUST fail.
    uint64_t staleExpected = st;
    uint64_t liveState = infiniti_dpu_retire_pack(8U, true, true, 0xFFFFFFFFU);
    const uint64_t staleClear = infiniti_dpu_retire_pack(infiniti_dpu_retire_gen(staleExpected), false, false, 0U);
    assert(!__atomic_compare_exchange_n(&liveState, &staleExpected, staleClear, false,
                                        __ATOMIC_ACQ_REL, __ATOMIC_RELAXED));
    assert(infiniti_dpu_retire_is_valid(liveState) && infiniti_dpu_retire_gen(liveState) == 8U);
    assert(infiniti_dpu_retire_frame(liveState) == 0xFFFFFFFFU);

    // Matching gen 8 CAS succeeds and clears valid/has_fc cleanly.
    uint64_t curExpected = liveState;
    const uint64_t curClear = infiniti_dpu_retire_pack(infiniti_dpu_retire_gen(curExpected), false, false, 0U);
    assert(__atomic_compare_exchange_n(&liveState, &curExpected, curClear, false,
                                       __ATOMIC_ACQ_REL, __ATOMIC_RELAXED));
    assert(!infiniti_dpu_retire_is_valid(liveState) && !infiniti_dpu_retire_has_fc(liveState));
    assert(infiniti_dpu_retire_gen(liveState) == 8U);

    // 2. Held-slot bitmask helper (ignores negative/out-of-range slots, masks bootRetiringMask to 4 bits).
    assert(infiniti_dpu_held_slot_mask(-1, -1, 0U) == 0U);
    assert(infiniti_dpu_held_slot_mask(0, -1, 0U) == (1U << 0));
    assert(infiniti_dpu_held_slot_mask(1, 2, 0U) == ((1U << 1) | (1U << 2)));
    assert(infiniti_dpu_held_slot_mask(-1, 3, (1U << 0) | (1U << 5)) == ((1U << 0) | (1U << 3)));
    assert(infiniti_dpu_held_slot_mask(4, 99, 0xFFU) == 0xFU);

    // 3. Slot L3 leaves pointer resolution & realistic 3444-page PLK110 surface PTE audit.
    const uint32_t totalPages = infiniti_dpu_pt_total_pages();
    std::vector<uint64_t> pt(static_cast<size_t>(totalPages) * 512U, 0ULL);
    constexpr uint32_t plkPanelPa = 0xFC800000U;
    constexpr uint64_t plkPanelBytes = 5088ULL * 2772ULL; // 3444 4 KiB pages
    constexpr uint64_t ptPa = 0x120000000ULL;
    constexpr uint64_t paLimit = 1ULL << 36;
    assert(infiniti_dpu_pt_init_tables(pt.data(), ptPa, plkPanelPa, plkPanelBytes, paLimit));

    assert(infiniti_dpu_pt_slot_l3_leaves(nullptr, INFINITI_DPU_SLOT_BASE) == nullptr);
    assert(infiniti_dpu_pt_slot_l3_leaves(pt.data(), 0U) == nullptr);
    assert(infiniti_dpu_pt_slot_l3_leaves(pt.data(), plkPanelPa) == nullptr);
    assert(infiniti_dpu_pt_slot_l3_leaves(pt.data(), INFINITI_DPU_SLOT_BASE + 0x1000U) == nullptr);
    assert(infiniti_dpu_pt_slot_l3_leaves(pt.data(), INFINITI_DPU_SLOT_BASE + 4U * INFINITI_DPU_SLOT_BYTES) == nullptr);

    constexpr unsigned kSurfPages = 3444U;
    std::vector<uint64_t> surfPages(kSurfPages);
    for (unsigned i = 0U; i < kSurfPages; ++i) {
        surfPages[i] = 0x900000000ULL + static_cast<uint64_t>(i) * 0x1000ULL;
    }
    const uint32_t slot2Iova = infiniti_dpu_pt_map_slot(pt.data(), 2U, surfPages.data(), kSurfPages, paLimit);
    assert(slot2Iova == INFINITI_DPU_SLOT_BASE + 2U * INFINITI_DPU_SLOT_BYTES);
    const uint64_t *leaves = infiniti_dpu_pt_slot_l3_leaves(pt.data(), slot2Iova);
    assert(leaves != nullptr);
    constexpr uint64_t kAddrMask36 = (1ULL << 36) - 4096ULL;
    assert((leaves[0] & kAddrMask36) == surfPages[0] && (leaves[0] & 3ULL) == 3ULL);
    assert((leaves[kSurfPages / 2U] & kAddrMask36) == surfPages[kSurfPages / 2U]);
    assert((leaves[kSurfPages - 1U] & kAddrMask36) == surfPages[kSurfPages - 1U]);
    // Critical NativeAdrenoScanoutSync.h:111 trailing-zero guard for pages < kMaxSlotPages.
    assert((leaves[kSurfPages] & 1ULL) == 0ULL);

    // 4. Seqlock slot metadata publish/snapshot/clear.
    InfinitiDpuSlotMeta meta{};
    InfinitiDpuSlotKey snap{};
    assert(!infiniti_dpu_slot_meta_snapshot(&meta, &snap));
    infiniti_dpu_slot_meta_publish(&meta, surfPages.data(), kSurfPages, slot2Iova, 11ULL);
    assert(infiniti_dpu_slot_meta_snapshot(&meta, &snap));
    assert(snap.first == surfPages[0] && snap.middle == surfPages[kSurfPages / 2U] &&
           snap.last == surfPages[kSurfPages - 1U] && snap.iova == slot2Iova &&
           snap.pages == kSurfPages && snap.mapping_serial == 11ULL);

    // Odd seqlock (in-progress writer) returns false without spinning forever.
    meta.seq |= 1U;
    assert(!infiniti_dpu_slot_meta_snapshot(&meta, &snap));
    meta.seq &= ~1U;
    assert(infiniti_dpu_slot_meta_snapshot(&meta, &snap));

    // Clear removes metadata cleanly.
    infiniti_dpu_slot_meta_clear(&meta);
    assert(!infiniti_dpu_slot_meta_snapshot(&meta, &snap));

#if defined(HAVE_NATIVE_DPU_BACKEND_H) && defined(HAVE_NATIVE_ADRENO_SCANOUT_SYNC_H)
    // 5. Cross-header ABI & end-to-end checkSurfacePages + PageIndex verification.
    static_assert(sizeof(NativeAdrenoScanoutSurface) == sizeof(native_dpu::SurfaceKey), "key size");
    static_assert(sizeof(InfinitiDpuSlotKey) == sizeof(native_dpu::SurfaceKey), "slot key size");
    NativeAdrenoScanoutSurface adrenoKey{
        surfPages[0], surfPages[kSurfPages / 2U], surfPages[kSurfPages - 1U],
        slot2Iova, kSurfPages, 11ULL
    };
    assert(native_adreno_scanout::checkSurfacePages(
               adrenoKey, leaves, [](uint64_t) { return NativeAdrenoScanoutDisjoint; }) ==
           NativeAdrenoScanoutDisjoint);
    const uint64_t badInteriorPfn = surfPages[1234U] >> 12;
    assert(native_adreno_scanout::checkSurfacePages(
               adrenoKey, leaves, [&](uint64_t pfn) {
                   return pfn == badInteriorPfn ? NativeAdrenoScanoutMixed : NativeAdrenoScanoutDisjoint;
               }) == NativeAdrenoScanoutMixed);

    auto *pidx = new native_adreno_scanout::PageIndex{};
    assert(pidx->build(adrenoKey, leaves));
    struct MockSpan { uint64_t offset, physical, bytes; };
    const MockSpan disjointSpan = {0ULL, 0x980000000ULL, 0x4000ULL};
    const MockSpan partialOverlapSpan = {0ULL, surfPages[2000U], 0x2000ULL};
    assert(!pidx->overlaps(&disjointSpan, 1U, 0ULL, 0x4000ULL));
    assert(pidx->overlaps(&partialOverlapSpan, 1U, 0ULL, 0x2000ULL));
    delete pidx;
#endif
}

void testScanoutSyncBusyKeysAndHwVsyncWakeFsm()
{
    struct MockScanoutDpu {
        bool live = true;
        uint32_t heldSlotMask = 0U;
        uint32_t lastFlipIova = 0xFC800000U;
        uint32_t retireDrainWakePending = 0U;
        uint64_t nextSerial = 0ULL;
        uint64_t slotRetireState[INFINITI_DPU_SLOT_COUNT]{};
        InfinitiDpuSlotMeta slotMeta[INFINITI_DPU_SLOT_COUNT]{};

        // Simulated hardware registers
        uint32_t srcAddr[2] = {0xFC800000U, 0xFC800000U};
        uint32_t curAddr[2] = {0xFC800000U, 0xFC800000U};
        bool flushPending = false;
        uint32_t intfMdpFrames = 200U;
        uint32_t wakeCalls = 0U;

        void mapSlot(unsigned s, uint64_t firstPa) {
            uint64_t pages[4] = {firstPa, firstPa + 0x1000ULL, firstPa + 0x2000ULL, firstPa + 0x3000ULL};
            const uint32_t iova = INFINITI_DPU_SLOT_BASE + s * INFINITI_DPU_SLOT_BYTES;
            infiniti_dpu_slot_meta_publish(&slotMeta[s], pages, 4U, iova, ++nextSerial);
        }

        void unmapSlot(unsigned s) {
            infiniti_dpu_slot_meta_clear(&slotMeta[s]);
        }

        void noteSlots(int shown, int pending, uint32_t bootMask) {
            heldSlotMask = infiniti_dpu_held_slot_mask(shown, pending, bootMask);
        }

        void flipTo(uint32_t iova) {
            const uint32_t prevIova = lastFlipIova;
            const int prevSlot = (iova != prevIova && prevIova >= INFINITI_DPU_SLOT_BASE)
                                     ? static_cast<int>((prevIova - INFINITI_DPU_SLOT_BASE) / INFINITI_DPU_SLOT_BYTES)
                                     : -1;
            const int newSlot = (iova != prevIova && iova >= INFINITI_DPU_SLOT_BASE)
                                    ? static_cast<int>((iova - INFINITI_DPU_SLOT_BASE) / INFINITI_DPU_SLOT_BYTES)
                                    : -1;
            if (prevSlot >= 0 && prevSlot < 4) {
                const uint32_t nextGen = infiniti_dpu_retire_gen(slotRetireState[prevSlot]) + 1U;
                slotRetireState[prevSlot] = infiniti_dpu_retire_pack(nextGen, true, true, intfMdpFrames);
            }
            lastFlipIova = iova;
            srcAddr[0] = iova;
            srcAddr[1] = iova;
            flushPending = true;
            if (newSlot >= 0 && newSlot < 4) {
                const uint32_t nextGen = infiniti_dpu_retire_gen(slotRetireState[newSlot]) + 1U;
                slotRetireState[newSlot] = infiniti_dpu_retire_pack(nextGen, false, false, 0U);
            }
        }

        bool iovaInUseEx(uint32_t iova, bool requireFcWhenCurValid) {
            if (!live || !iova) return false;
            const int sIdx = (iova >= INFINITI_DPU_SLOT_BASE &&
                              iova < INFINITI_DPU_SLOT_BASE + 4U * INFINITI_DPU_SLOT_BYTES)
                                 ? static_cast<int>((iova - INFINITI_DPU_SLOT_BASE) / INFINITI_DPU_SLOT_BYTES)
                                 : -1;
            uint64_t st = (sIdx >= 0) ? slotRetireState[sIdx] : 0ULL;
            const bool retiring = (sIdx >= 0) && infiniti_dpu_retire_is_valid(st);
            const uint32_t rfc = retiring ? infiniti_dpu_retire_frame(st) : 0U;
            const bool hasFc = retiring && infiniti_dpu_retire_has_fc(st);
            const bool busy = infiniti_dpu_slot_hw_busy_ex(iova, srcAddr, curAddr, 2U, flushPending,
                                                           retiring, hasFc, rfc, intfMdpFrames,
                                                           requireFcWhenCurValid);
            if (!busy && sIdx >= 0 && retiring &&
                (requireFcWhenCurValid || !hasFc || intfMdpFrames != rfc)) {
                const uint64_t cleared = infiniti_dpu_retire_pack(infiniti_dpu_retire_gen(st), false, false, 0U);
                if (__atomic_compare_exchange_n(&slotRetireState[sIdx], &st, cleared, false,
                                                __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) {
                    retireDrainWakePending = 1U;
                }
            }
            return busy;
        }

        bool scanoutBusy(uint64_t firstPa) {
            if (!firstPa || !live) return false;
            for (unsigned s = 0U; s < INFINITI_DPU_SLOT_COUNT; ++s) {
                InfinitiDpuSlotKey key{};
                if (!infiniti_dpu_slot_meta_snapshot(&slotMeta[s], &key)) continue;
                if (key.first != firstPa) continue;
                const bool held = ((heldSlotMask & (1U << s)) != 0U) || (lastFlipIova == key.iova);
                if (infiniti_dpu_slot_is_scanout_busy(true, &key, firstPa, held,
                                                      held ? true : iovaInUseEx(key.iova, true))) {
                    return true;
                }
            }
            return false;
        }

        unsigned activeKeys(InfinitiDpuSlotKey *out, unsigned cap) {
            if (!out || !cap || !live) return 0U;
            unsigned n = 0U;
            for (unsigned s = 0U; s < INFINITI_DPU_SLOT_COUNT && n < cap; ++s) {
                const uint32_t slotIova = INFINITI_DPU_SLOT_BASE + s * INFINITI_DPU_SLOT_BYTES;
                const bool active = ((heldSlotMask & (1U << s)) != 0U) ||
                                    (lastFlipIova == slotIova) ||
                                    infiniti_dpu_retire_is_valid(slotRetireState[s]);
                if (!active) continue;
                if (infiniti_dpu_slot_meta_snapshot(&slotMeta[s], &out[n])) ++n;
            }
            return n;
        }

        bool pollRetiringAndWake() {
            bool woke = false;
            for (unsigned s = 0U; s < INFINITI_DPU_SLOT_COUNT; ++s) {
                if (!infiniti_dpu_retire_is_valid(slotRetireState[s])) continue;
                const uint32_t slotIova = INFINITI_DPU_SLOT_BASE + s * INFINITI_DPU_SLOT_BYTES;
                if (!iovaInUseEx(slotIova, true)) woke = true;
            }
            if (retireDrainWakePending) {
                retireDrainWakePending = 0U;
                woke = true;
            }
            if (woke) ++wakeCalls;
            return woke;
        }
    } m;

    constexpr uint64_t kPaA = 0x910000000ULL;
    constexpr uint64_t kPaB = 0x920000000ULL;
    constexpr uint64_t kPaC = 0x930000000ULL;
    const uint32_t iova0 = INFINITI_DPU_SLOT_BASE;
    const uint32_t iova1 = INFINITI_DPU_SLOT_BASE + INFINITI_DPU_SLOT_BYTES;
    const uint32_t iova2 = INFINITI_DPU_SLOT_BASE + 2U * INFINITI_DPU_SLOT_BYTES;
    InfinitiDpuSlotKey keys[4]{};

    // Map surfaces A, B, C into slots 0, 1, 2 -> none active until flipped.
    m.mapSlot(0U, kPaA);
    m.mapSlot(1U, kPaB);
    m.mapSlot(2U, kPaC);
    assert(!m.scanoutBusy(kPaA) && !m.scanoutBusy(kPaB) && !m.scanoutBusy(kPaC));
    assert(m.activeKeys(keys, 4U) == 0U);

    // Flip A (slot 0) and latch it.
    m.flipTo(iova0);
    m.noteSlots(-1, 0, 0U);
    assert(m.scanoutBusy(kPaA) && !m.scanoutBusy(kPaB));
    assert(m.activeKeys(keys, 4U) == 1U && keys[0].first == kPaA);
    m.curAddr[0] = iova0; m.curAddr[1] = iova0; m.flushPending = false;
    m.noteSlots(0, -1, 0U);
    assert(m.scanoutBusy(kPaA));

    // Flip B (slot 1) while A is on screen: both A and B MUST be busy and reported in activeKeys.
    m.flipTo(iova1);
    m.noteSlots(0, 1, 0U);
    assert(m.scanoutBusy(kPaA) && m.scanoutBusy(kPaB) && !m.scanoutBusy(kPaC));
    assert(m.activeKeys(keys, 4U) == 2U);

    // Latch completes at same INTF_MDP_FRAMES (200) for 120 Hz:
    //   - latch check (requireFcWhenCurValid=false) confirms immediately!
    //   - shownSlot moves 0 -> 1, pendingSlot -> -1.
    //   - BUT scanoutBusy(A) MUST STILL BE TRUE until INTF_MDP_FRAMES advances past 200!
    m.curAddr[0] = iova1; m.curAddr[1] = iova1; m.flushPending = false;
    assert(!m.iovaInUseEx(iova0, false));
    m.noteSlots(1, -1, 0U);
    assert(m.scanoutBusy(kPaA));
    assert(m.scanoutBusy(kPaB));
    assert(m.activeKeys(keys, 4U) == 2U); // A (retiring) + B (shown)

    // hwVsyncTick before INTF_MDP_FRAMES increments: still busy, no premature wake.
    assert(!m.pollRetiringAndWake());
    assert(m.scanoutBusy(kPaA) && m.wakeCalls == 0U);

    // Next hwVsyncTick after INTF_MDP_FRAMES advances 200 -> 201: drains slot 0 AND wakes GPU!
    m.intfMdpFrames = 201U;
    assert(m.pollRetiringAndWake());
    assert(m.wakeCalls == 1U);
    assert(!m.scanoutBusy(kPaA));
    assert(m.scanoutBusy(kPaB));
    assert(m.activeKeys(keys, 4U) == 1U && keys[0].first == kPaB);

    // Scenario 3: flip B -> C at frame 201, latch at 201, frame advances to 202,
    // a concurrent GPU thread calls scanoutBusy(B) BEFORE hwVsyncTick (clearing retireValid
    // and latching retireDrainWakePending=1). hwVsyncTick MUST STILL fire wakeCalls++!
    m.flipTo(iova2);
    m.noteSlots(1, 2, 0U);
    m.curAddr[0] = iova2; m.curAddr[1] = iova2; m.flushPending = false;
    assert(!m.iovaInUseEx(iova1, false));
    m.noteSlots(2, -1, 0U);
    assert(m.scanoutBusy(kPaB));
    m.intfMdpFrames = 202U;
    assert(!m.scanoutBusy(kPaB)); // concurrent caller clears retireValid, sets retireDrainWakePending=1
    assert(m.retireDrainWakePending == 1U);
    assert(m.pollRetiringAndWake()); // hwVsyncTick MUST still wake sleeping GPU threads!
    assert(m.wakeCalls == 2U && m.retireDrainWakePending == 0U);

    // Duplicate firstPa across two slots (slot 0 idle, slot 3 active): MUST still report busy!
    m.mapSlot(3U, kPaA);
    m.noteSlots(2, 3, 0U);
    assert(m.scanoutBusy(kPaA));
    m.noteSlots(2, -1, 0U);
    assert(!m.scanoutBusy(kPaA));

    // Unmap clears metadata cleanly; stop (!live) reports false and 0 active keys.
    m.unmapSlot(2U);
    assert(!m.scanoutBusy(kPaC));
    m.mapSlot(2U, kPaC);
    assert(m.scanoutBusy(kPaC));
    m.live = false;
    assert(!m.scanoutBusy(kPaC));
    assert(m.activeKeys(keys, 4U) == 0U);
}

void testAdaptiveWaitLatchTimestampAndCriticalTimerFsm()
{
    // 1. Adaptive wait policy: strictly <=200 us cumulative spin, then 200 us sleep steps, exact budget.
    for (uint32_t budget : {0U, 15U, 100U, 200U, 250U, 10000U, 12000U, 25000U}) {
        uint32_t elapsed = 0U;
        uint32_t spinTotal = 0U;
        uint32_t sleepTotal = 0U;
        bool sawSleep = false;
        for (unsigned iter = 0U; iter < 500U; ++iter) {
            bool shouldSleep = false;
            const uint32_t step = infiniti_dpu_wait_next_step_us(elapsed, budget, &shouldSleep);
            if (step == 0U) {
                assert(!shouldSleep);
                break;
            }
            if (shouldSleep) {
                sawSleep = true;
                assert(elapsed >= INFINITI_DPU_WAIT_SPIN_CAP_US);
                assert(step <= INFINITI_DPU_WAIT_SLEEP_STEP_US);
                sleepTotal += step;
            } else {
                assert(!sawSleep); // Never reverts to spinning after entering sleep phase.
                assert(step <= INFINITI_DPU_WAIT_SPIN_STEP_US);
                spinTotal += step;
            }
            elapsed += step;
        }
        assert(elapsed == budget);
        assert(spinTotal <= INFINITI_DPU_WAIT_SPIN_CAP_US);
        if (budget <= INFINITI_DPU_WAIT_SPIN_CAP_US) {
            assert(spinTotal == budget && sleepTotal == 0U && !sawSleep);
        } else {
            assert(spinTotal == INFINITI_DPU_WAIT_SPIN_CAP_US && sleepTotal == budget - INFINITI_DPU_WAIT_SPIN_CAP_US && sawSleep);
        }
    }
    assert(infiniti_dpu_wait_next_step_us(100U, 100U, nullptr) == 0U);

    // 2. Hardware VBlank timestamp passthrough into latchTick confirmedTime / RelbufInfo:
    //    accepts snap.abs_time strictly within [latchStart, latchNow], rejects stale/future/zero.
    assert(infiniti_dpu_latch_confirm_abs(1000ULL, 900ULL, 1050ULL) == 1000ULL);
    assert(infiniti_dpu_latch_confirm_abs(900ULL, 900ULL, 1050ULL) == 900ULL);
    assert(infiniti_dpu_latch_confirm_abs(1050ULL, 900ULL, 1050ULL) == 1050ULL);
    assert(infiniti_dpu_latch_confirm_abs(0ULL, 900ULL, 1050ULL) == 1050ULL);
    assert(infiniti_dpu_latch_confirm_abs(899ULL, 900ULL, 1050ULL) == 1050ULL);   // stale ISR before flip
    assert(infiniti_dpu_latch_confirm_abs(1051ULL, 900ULL, 1050ULL) == 1050ULL);  // impossible future ts

    // 3. CriticalTimer generation FSM (normal fire, cancel, re-arm, out-of-order late callback, 32-bit wrap).
    volatile uint32_t firedGen = 0U;
    uint32_t gen = 0U;
    bool armed = false;

    // Normal arm -> fire -> dispatch -> disarm.
    gen = 1U;
    armed = true;
    assert(!infiniti_dpu_timer_should_dispatch(armed, gen, firedGen));
    infiniti_dpu_timer_note_fired(&firedGen, 1U);
    assert(firedGen == 1U);
    assert(infiniti_dpu_timer_should_dispatch(armed, gen, firedGen));
    armed = false;
    assert(!infiniti_dpu_timer_should_dispatch(armed, gen, firedGen));

    // Cancel before fire: stale callback gen=2 must NOT trigger dispatch.
    gen = 2U;
    armed = true;
    armed = false;
    ++gen; // gen=3 (cancelled)
    infiniti_dpu_timer_note_fired(&firedGen, 2U);
    assert(!infiniti_dpu_timer_should_dispatch(armed, gen, firedGen));

    // Re-arm gen=4 while stale gen=2 is delayed; gen=4 fires first, then delayed gen=2 must NOT clobber firedGen=4!
    gen = 4U;
    armed = true;
    infiniti_dpu_timer_note_fired(&firedGen, 4U);
    infiniti_dpu_timer_note_fired(&firedGen, 2U);
    assert(firedGen == 4U);
    assert(infiniti_dpu_timer_should_dispatch(armed, gen, firedGen));

    // 32-bit wraparound: 0xFFFFFFFE -> 0xFFFFFFFF -> 0 -> 1.
    firedGen = 0xFFFFFFFEU;
    infiniti_dpu_timer_note_fired(&firedGen, 0xFFFFFFFFU);
    assert(firedGen == 0xFFFFFFFFU);
    infiniti_dpu_timer_note_fired(&firedGen, 0U);
    assert(firedGen == 0U);
    infiniti_dpu_timer_note_fired(&firedGen, 0xFFFFFFFFU); // stale pre-wrap must not clobber 0
    assert(firedGen == 0U);
    infiniti_dpu_timer_note_fired(&firedGen, 1U);
    assert(firedGen == 1U);
    assert(infiniti_dpu_timer_should_dispatch(true, 1U, firedGen));
}

void testUbwc60ConstantsPackingBusyAndSlotBaseInvariant()
{
    // 1. MDSS top UBWC 6.0, SSPP CMN QoS, REC0 offsets, SMMU sACR/CB_ACTLR, and format/unpack constants.
    static_assert(INFINITI_DPU_MDSS_UBWC_DEC_HW_VER == 0x058U, "UBWC_DEC_HW_VERSION");
    static_assert(INFINITI_DPU_MDSS_UBWC_STATIC == 0x144U && INFINITI_DPU_UBWC_STATIC_VAL == 0x0000103EU, "UBWC_STATIC");
    static_assert(INFINITI_DPU_MDSS_UBWC_CTRL_2 == 0x150U && INFINITI_DPU_UBWC_CTRL_2_VAL == 0x00000005U, "UBWC_CTRL_2");
    static_assert(INFINITI_DPU_MDSS_UBWC_PRED_MODE == 0x154U && INFINITI_DPU_UBWC_PRED_MODE_VAL == 0x00000001U, "UBWC_PRED_MODE");
    static_assert(INFINITI_DPU_SMMU_GR0_SACR == 0x010U && INFINITI_DPU_SMMU_SACR_CACHE_LOCK == (1U << 26), "sACR");
    static_assert(INFINITI_DPU_SMMU_CB_ACTLR == 0x004U && INFINITI_DPU_SMMU_CB_ACTLR_VAL == 1U, "CB_ACTLR");
    static_assert(INFINITI_DPU_SSPP_SYS_CACHE_MODE == 0x24U, "SYS_CACHE_MODE");
    static_assert(INFINITI_DPU_SSPP_QOS_CTRL == 0x28U && INFINITI_DPU_QOS_CTRL_DANGER_SAFE_EN == 1U, "QOS_CTRL");
    static_assert(INFINITI_DPU_SSPP_DANGER_LUT == 0x2CU && INFINITI_DPU_DANGER_LUT_VAL == 0x0000FFFFU, "DANGER_LUT");
    static_assert(INFINITI_DPU_SSPP_SAFE_LUT == 0x30U && INFINITI_DPU_SAFE_LUT_VAL == 0x0000FF00U, "SAFE_LUT");
    static_assert(INFINITI_DPU_SSPP_CREQ_LUT_0 == 0x34U && INFINITI_DPU_CREQ_LUT_0_VAL == 0x44556666U, "CREQ_LUT_0");
    static_assert(INFINITI_DPU_SSPP_CREQ_LUT_1 == 0x38U && INFINITI_DPU_CREQ_LUT_1_VAL == 0x00112233U, "CREQ_LUT_1");
    static_assert(INFINITI_DPU_REC_SRC1_ADDR == 0x50U && INFINITI_DPU_REC_SRC2_ADDR == 0x54U &&
                  INFINITI_DPU_REC_SRC3_ADDR == 0x58U && INFINITI_DPU_REC_YSTRIDE1 == 0x60U &&
                  INFINITI_DPU_REC_CUR_SRC2_ADDR == 0x6CU && INFINITI_DPU_REC_CDP_CNTL == 0x78U &&
                  INFINITI_DPU_REC_UBWC_STATIC_CTRL == 0x90U &&
                  INFINITI_DPU_REC_META_ERROR_STATUS == 0xCCU &&
                  INFINITI_DPU_REC_UBWC_ERROR_STATUS == 0xD0U, "REC0 UBWC offsets");
    static_assert(INFINITI_DPU_CDP_CNTL_LINEAR == 0x9U && INFINITI_DPU_CDP_CNTL_UBWC == 0xFU, "CDP_CNTL");
    static_assert(INFINITI_DPU_UBWC_STATIC_CTRL_RGB8 == 0xC0000000U, "UBWC_STATIC_CTRL");
    static_assert(INFINITI_DPU_UBWC_FORMAT_RGB8 == 0x800237FFU, "UBWC SRC_FORMAT");
    static_assert(INFINITI_DPU_UBWC_UNPACK_RGBA == 0x03010002U &&
                  INFINITI_DPU_UBWC_UNPACK_RGBA != 0x01000203U &&
                  INFINITI_DPU_UBWC_UNPACK_RGBA != 0x03020001U, "UBWC SRC_UNPACK_PATTERN");
    static_assert(INFINITI_DPU_REC_OP_BWC_EN == (1U << 0) &&
                  INFINITI_DPU_REC_OP_PE_OVERRIDE == (1U << 31), "UBWC REC_OP flags");
    static_assert(INFINITI_DPU_UBWC_ERR_CLEAR == 0x80000000U && INFINITI_DPU_UBWC_ERR_MASK == 0x7FFFFFFFU, "UBWC ERR");

    // 2. Hardware version & sACR CACHE_LOCK clear helpers.
    assert(infiniti_dpu_ubwc_hw_ver_ok(0x60000000U));
    assert(infiniti_dpu_ubwc_hw_ver_ok(0x60010002U));
    assert(!infiniti_dpu_ubwc_hw_ver_ok(0x50000000U));
    assert(!infiniti_dpu_ubwc_hw_ver_ok(0x40000000U));
    assert(!infiniti_dpu_ubwc_hw_ver_ok(0x00000000U));
    assert(infiniti_dpu_ubwc_decoder_matches(0x60000000U, 0x103EU, 5U, 1U));
    assert(!infiniti_dpu_ubwc_decoder_matches(0x50000000U, 0x103EU, 5U, 1U));
    assert(!infiniti_dpu_ubwc_decoder_matches(0x60000000U, 0xFFFFFFFFU, 5U, 1U));
    assert(!infiniti_dpu_ubwc_decoder_matches(0x60000000U, 0x103EU, 4U, 1U));
    assert(!infiniti_dpu_ubwc_decoder_matches(0x60000000U, 0x103EU, 5U, 0U));
    assert(infiniti_dpu_sacr_clear_cache_lock(0x04000001U) == 0x00000001U);
    assert(infiniti_dpu_sacr_clear_cache_lock(0x00000001U) == 0x00000001U);

    // 3. YSTRIDE0 packing (UBWC) & high-half clearing (linear).
    assert(infiniti_dpu_pack_ystride0(0x1400U, 0x0080U) == 0x00801400U);
    assert(infiniti_dpu_pack_ystride0(0x13E0U, 0U) == 0x000013E0U);
    assert((infiniti_dpu_pack_ystride0(0x13E0U, 0U) >> 16) == 0U);
    assert(infiniti_dpu_pack_ystride0(0x1FFFFU, 0x100B0U) == 0x00B0FFFFU);

    // 4. Exact FDL and vendor RGB8888 layout for 1272x2772.
    constexpr uint32_t width = 1272U, height = 2772U;
    const auto align = [](unsigned value, unsigned n) { return (value + n - 1U) & ~(n - 1U); };
    const uint32_t pixelPitch = align(width * 4U, 256U);
    const uint32_t metaPitch = align((width + 15U) / 16U, 64U);
    const uint32_t pixelOffset = align(metaPitch * align((height + 3U) / 4U, 16U), 4096U);
    const uint32_t totalBytes = pixelOffset + align(pixelPitch * align(height, 16U), 4096U);
    assert(infiniti_dpu_validate_ubwc_params(pixelOffset, pixelPitch, metaPitch, totalBytes));
    assert(!infiniti_dpu_validate_ubwc_params(pixelOffset - 4096U, pixelPitch, metaPitch, totalBytes));
    assert(!infiniti_dpu_validate_ubwc_params(pixelOffset, 1272U * 4U, metaPitch, totalBytes));
    assert(!infiniti_dpu_validate_ubwc_params(pixelOffset, pixelPitch, metaPitch + 64U, totalBytes));
    assert(!infiniti_dpu_validate_ubwc_params(pixelOffset, pixelPitch, metaPitch, totalBytes - 4096U));
    const InfinitiDpuUbwcParams ubwc{pixelOffset, pixelPitch, metaPitch, totalBytes};
    const uint32_t ubwcPages = totalBytes / 4096U;
    assert(infiniti_dpu_ubwc_covers_mapping(&ubwc, ubwcPages));
    assert(infiniti_dpu_ubwc_covers_mapping(&ubwc, align(ubwcPages, 4U)));
    assert(!infiniti_dpu_ubwc_covers_mapping(&ubwc, ubwcPages - 1U));
    assert(!infiniti_dpu_ubwc_covers_mapping(&ubwc, INFINITI_DPU_SLOT_PAGES + 1U));
    assert(!infiniti_dpu_ubwc_covers_mapping(nullptr, ubwcPages));
    assert(infiniti_dpu_ubwc_fenced(true, 0, 163U, 164U));
    assert(!infiniti_dpu_ubwc_fenced(false, 0, 163U, 164U));
    assert(!infiniti_dpu_ubwc_fenced(true, 0, 0, 164U));
    assert(!infiniti_dpu_ubwc_fenced(true, 1U, 163U, 164U));
    assert(!infiniti_dpu_ubwc_fenced(true, 16U, 163U, 164U));
    assert(!infiniti_dpu_ubwc_fenced(true, 0, 163U, 419U));
    assert(!infiniti_dpu_ubwc_fenced(true, 0, 165U, 164U));

    // 5. SRC0/CUR_SRC0/SRC2/CUR_SRC2 busy detection across slot base and pixelOffset addresses.
    constexpr uint32_t slot0 = INFINITI_DPU_SLOT_BASE;
    constexpr uint32_t slot1 = INFINITI_DPU_SLOT_BASE + INFINITI_DPU_SLOT_BYTES;
    constexpr uint32_t panel = 0xFC800000U;
    const uint32_t src0Ubwc = infiniti_dpu_ubwc_flip_src0_iova(slot0, &ubwc);
    assert(src0Ubwc == slot0 + pixelOffset);
    assert(infiniti_dpu_ubwc_flip_src0_iova(slot0, nullptr) == slot0);

    uint32_t s0[2] = {panel, panel};
    uint32_t c0[2] = {panel, panel};
    uint32_t s2[2] = {0U, 0U};
    uint32_t c2[2] = {0U, 0U};
    assert(!infiniti_dpu_slot_hw_busy_planes(slot0, s0, c0, s2, c2, 2U, false, false, true, 1U, 2U, true));
    // SRC0 at slot0 + pixelOffset -> busy
    s0[1] = src0Ubwc;
    assert(infiniti_dpu_slot_hw_busy_planes(slot0, s0, c0, s2, c2, 2U, false, false, true, 1U, 2U, true));
    s0[1] = panel;
    // CUR_SRC0 at slot0 + pixelOffset -> busy
    c0[0] = src0Ubwc;
    assert(infiniti_dpu_slot_hw_busy_planes(slot0, s0, c0, s2, c2, 2U, false, false, true, 1U, 2U, true));
    c0[0] = panel;
    // SRC2 (metadata base) in slot0 -> busy even when SRC0/CUR_SRC0 point to slot1/panel
    s0[0] = slot1; s0[1] = slot1;
    c0[0] = slot1; c0[1] = slot1;
    s2[0] = slot0;
    assert(infiniti_dpu_slot_hw_busy_planes(slot0, s0, c0, s2, c2, 2U, false, false, true, 1U, 2U, true));
    s2[0] = 0U;
    // CUR_SRC2 (live metadata base) in slot0 -> busy even when flush cleared and frame advanced
    c2[1] = slot0 + 0x2000U;
    assert(infiniti_dpu_slot_hw_busy_planes(slot0, s0, c0, s2, c2, 2U, false, true, true, 10U, 11U, true));
    c2[1] = slot1;
    assert(!infiniti_dpu_slot_hw_busy_planes(slot0, s0, c0, s2, c2, 2U, false, true, true, 10U, 11U, true));

    // 6. lastFlipIova slot-base invariant: UBWC SRC0 is slot0 + pixelOffset, but lastFlipIova stores slot0.
    const uint32_t lastFlipIova = slot0;
    assert(lastFlipIova != src0Ubwc);
    InfinitiDpuSlotMeta meta{};
    uint64_t pages[4] = {0x940000000ULL, 0x940001000ULL, 0x940002000ULL, 0x940003000ULL};
    infiniti_dpu_slot_meta_publish(&meta, pages, 4U, slot0, 7U);
    InfinitiDpuSlotKey key{};
    assert(infiniti_dpu_slot_meta_snapshot(&meta, &key));
    assert(lastFlipIova == key.iova);
    assert(infiniti_dpu_slot_is_scanout_busy(true, &key, pages[0], lastFlipIova == key.iova, false));

    // 7. infiniti_dpu_match_pipes populates base_offs[] for QoS register access.
    InfinitiDpuPipeSample samples[INFINITI_DPU_SSPP_COUNT]{};
    samples[0] = {panel, panel, 5088U, (2772U << 16) | 636U, 0U, (2772U << 16) | 636U, 0x1U};
    samples[1] = {panel, panel, 5088U, (2772U << 16) | 636U, 636U, (2772U << 16) | 636U, 0x1U};
    InfinitiDpuMatchedPipes matched{};
    assert(infiniti_dpu_match_pipes(samples, panel, 1272U, 2772U, 5088U, &matched));
    assert(matched.base_offs[0] == 0x2C000U && matched.base_offs[1] == 0x35000U);
    assert(matched.rec0_offs[0] == 0x2D000U && matched.rec0_offs[1] == 0x36000U);

    // 8. Mirror freshness / monotonic producer (including repeat ==) / epoch change / matches_claimed contract.
    struct MockCompanionEntry {
        uint64_t anchorPa;
        const void *desc;
        uint32_t lastEpoch, lastProducer;
    };
    const int tagA = 1, tagB = 2;
    MockCompanionEntry entry{0x940000000ULL, &tagA, 0U, 0U};
    auto claim = [&](uint64_t anchor, const void *desc, uint32_t epoch, uint32_t producer) {
        anchor &= 0x0000FFFFFFFFF000ULL;
        if (!anchor || !desc || !producer || entry.anchorPa != anchor || entry.desc != desc) return false;
        const bool fresh = infiniti_dpu_ubwc_claim_check(entry.lastEpoch, entry.lastProducer, epoch, producer);
        if (fresh) {
            entry.lastEpoch = epoch;
            entry.lastProducer = producer;
        }
        return fresh;
    };
    auto matchesClaimed = [&](uint64_t anchor, const void *desc, uint32_t epoch, uint32_t producer) {
        anchor &= 0x0000FFFFFFFFF000ULL;
        if (!anchor || !desc || !producer || entry.anchorPa != anchor || entry.desc != desc) return false;
        return infiniti_dpu_ubwc_matches_claimed_check(entry.lastEpoch, entry.lastProducer, epoch, producer);
    };
    assert(!infiniti_dpu_ubwc_claim_check(0U, 0U, 1U, 0U));
    assert(!infiniti_dpu_ubwc_matches_claimed_check(1U, 0U, 1U, 0U));
    assert(!infiniti_dpu_ubwc_matches_claimed_check(1U, 0U, 1U, 10U));
    assert(!claim(0ULL, &tagA, 1U, 10U));
    assert(!claim(0x940000000ULL, &tagB, 1U, 10U));
    assert(!claim(0x940000000ULL, &tagA, 1U, 0U));
    assert(!matchesClaimed(0x940000000ULL, &tagA, 1U, 10U));
    assert(claim(0x940000000ULL, &tagA, 1U, 10U));
    assert(matchesClaimed(0x940000000ULL, &tagA, 1U, 10U));
    assert(matchesClaimed(0x940000123ULL, &tagA, 1U, 10U));
    assert(!matchesClaimed(0ULL, &tagA, 1U, 10U));
    assert(!matchesClaimed(0x940001000ULL, &tagA, 1U, 10U));
    assert(!matchesClaimed(0x940000000ULL, &tagB, 1U, 10U));
    assert(!matchesClaimed(0x940000000ULL, &tagA, 1U, 0U));
    assert(!matchesClaimed(0x940000000ULL, &tagA, 1U, 9U));
    assert(!matchesClaimed(0x940000000ULL, &tagA, 2U, 10U));
    // Repeated producer == lastProducer is allowed; older producer < lastProducer is still rejected.
    assert(claim(0x940000000ULL, &tagA, 1U, 10U));
    assert(!claim(0x940000000ULL, &tagA, 1U, 9U));
    assert(claim(0x940000000ULL, &tagA, 1U, 11U));
    assert(matchesClaimed(0x940000000ULL, &tagA, 1U, 11U));
    assert(!matchesClaimed(0x940000000ULL, &tagA, 1U, 10U));
    assert(claim(0x940000000ULL, &tagA, 2U, 1U));
    assert(claim(0x940000000ULL, &tagA, 2U, 1U));
    assert(matchesClaimed(0x940000000ULL, &tagA, 2U, 1U));
    assert(!matchesClaimed(0x940000000ULL, &tagA, 1U, 1U));
    // Wraparound: on epoch 3, 0xFFFFFFFF -> 1 is newer, 0xFFFFFFFF -> 0xFFFFFFFE is older.
    assert(claim(0x940000000ULL, &tagA, 3U, 0xFFFFFFFFU));
    assert(!claim(0x940000000ULL, &tagA, 3U, 0xFFFFFFFEU));
    assert(claim(0x940000000ULL, &tagA, 3U, 0xFFFFFFFFU));
    assert(claim(0x940000000ULL, &tagA, 3U, 1U));
    assert(matchesClaimed(0x940000000ULL, &tagA, 3U, 1U));
}

} // namespace

int main()
{
    testPickFreeBankPlk110Boot123();
    testDynamicAsidAllocation();
    testExactSplashL3RoPageTables();
    testDynamicIntfAndMdssIntrClassification();
    testCommandModeSlotReuseSafety();
    testVsyncSleepStateMachineAndStats();
    testTimeoutRollbackBootRetiringMaskFsm();
    testPipeAndCtlMatch();
    testAutorefSleepPauseAndRestore();
    testDisplayPowerEventSleepWakeFsm();
    testHwVsyncDirectWatchdogAndBlankDrainFsm();
    testLatchTickPrevBusyAndRelbufGuardFsm();
    testScanoutSyncLeavesMetaAndRetirePack();
    testScanoutSyncBusyKeysAndHwVsyncWakeFsm();
    testAdaptiveWaitLatchTimestampAndCriticalTimerFsm();
    testUbwc60ConstantsPackingBusyAndSlotBaseInvariant();
    std::puts("PASS: InfinitiDpuDirect PLK110 bank=79(sctlr=0xe0), dynamic ASID, exact L3 RO splash, "
              "cmd-mode slot guard, dynamic INTF/TEAR_INTR, vsync sleep FSM, powerEvent hook FSM, "
              "TE direct vsync/watchdog + blank drain FSM, timeout rollback, DPU13<->Adreno scanout sync, "
              "adaptive <=200us spin/sleep wait, HW VBlank confirmAbs, CriticalTimer gen FSM, and UBWC 6.0");
    return 0;
}
