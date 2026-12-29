// SPDX-License-Identifier: BSD-2-Clause-Patent
// SM8850 (OnePlus 15 / PLK110) DPU 13.0 Zero-Copy Hardware Direct Scanout
// and Command-Mode Hardware VBlank IRQ (INTF_1_TEAR_INTR, GICv3 SPI 83 / INTID 115).
#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// MDSS / DPU 13.0 (SM8850 / Kaanapali) MMIO map
#define INFINITI_DPU_MDSS_PA             0x09800000ULL
#define INFINITI_DPU_MDSS_SIZE           0x001C9000U
#define INFINITI_DPU_MDSS_HW_VER         0x0000U
#define INFINITI_DPU_MDSS_HW_INTR_STATUS 0x0010U
#define INFINITI_DPU_MDSS_HW_INTR_MDP    (1U << 0)
#define INFINITI_DPU_MDSS_HW_INTR_DSI0   (1U << 4)
#define INFINITI_DPU_MDSS_HW_INTR_DSI1   (1U << 5)
#define INFINITI_DPU_MDSS_HW_INTR_BLOCKING \
    (INFINITI_DPU_MDSS_HW_INTR_MDP | INFINITI_DPU_MDSS_HW_INTR_DSI0 | INFINITI_DPU_MDSS_HW_INTR_DSI1)
#define INFINITI_DPU_MDP_HW_VER          0x1000U
#define INFINITI_DPU_DISP_INTF_SEL       0x1004U
#define INFINITI_DPU_HW_VER_DPU13        0xD0000000U

// MDSS Top UBWC 6.0 (SM8850 / Kaanapali)
#define INFINITI_DPU_MDSS_UBWC_DEC_HW_VER 0x058U
#define INFINITI_DPU_MDSS_UBWC_STATIC     0x144U
#define INFINITI_DPU_MDSS_UBWC_CTRL_2     0x150U
#define INFINITI_DPU_MDSS_UBWC_PRED_MODE  0x154U
#define INFINITI_DPU_UBWC_STATIC_VAL      0x0000103EU
#define INFINITI_DPU_UBWC_CTRL_2_VAL      0x00000005U
#define INFINITI_DPU_UBWC_PRED_MODE_VAL   0x00000001U

// MDP Top Interrupts (MDP sits at MDSS + 0x1000)
#define INFINITI_DPU_MDP_INTR2_EN        0x1008U
#define INFINITI_DPU_MDP_INTR2_STATUS    0x100CU
#define INFINITI_DPU_MDP_INTR_EN         0x1010U
#define INFINITI_DPU_MDP_INTR_STATUS     0x1014U
#define INFINITI_DPU_MDP_INTR_CLEAR      0x1018U
#define INFINITI_DPU_MDP_HIST_INTR_EN    0x101CU
#define INFINITI_DPU_MDP_HIST_INTR_ST    0x1020U
#define INFINITI_DPU_MDP_HIST_INTR_CLR   0x1024U
#define INFINITI_DPU_MDP_INTR2_CLEAR     0x102CU

// CTL0..5 (MDSS + 0x20000 + c * 0x1000)
#define INFINITI_DPU_CTL_BASE            0x20000U
#define INFINITI_DPU_CTL_STEP            0x1000U
#define INFINITI_DPU_CTL_COUNT           6U
#define INFINITI_DPU_CTL_LAYER0          0x000U
#define INFINITI_DPU_CTL_LAYER1          0x004U
#define INFINITI_DPU_CTL_TOP             0x014U
#define INFINITI_DPU_CTL_FLUSH           0x018U
#define INFINITI_DPU_CTL_START           0x01CU
#define INFINITI_DPU_CTL_INTF_ACTIVE     0x0F4U
#define INFINITI_DPU_CTL_FETCH_ACTIVE    0x0FCU
#define INFINITI_DPU_CTL_FLUSH_CTL_BIT   (1U << 17)

// SSPP v13.0: 10 pipes (VIG0..3, DMA0..5); common regs at pipe.base, rectangle regs in REC0 (+0x1000)
#define INFINITI_DPU_SSPP_COUNT          10U
#define INFINITI_DPU_SSPP_SYS_CACHE_MODE 0x24U
// SM8850 SSPP_CMN_SYS_CACHE_MODE (+0x24) bits verified against sde_hw_sspp.c:1178-1198
// and sde_hw_sspp_v1.c:914-931; DPU13 (major >= C00) uses a 6-bit SCID field [13:8].
#define INFINITI_DPU_SSPP_SYS_CACHE_RD_EN      (1U << 15)
#define INFINITI_DPU_SSPP_SYS_CACHE_SCID_MASK  0x3F00U
#define INFINITI_DPU_SSPP_SYS_CACHE_SCID_SHIFT 8U
#define INFINITI_DPU_SSPP_SYS_CACHE_NO_ALLOC   (1U << 4)
#define INFINITI_DPU_SSPP_SYS_CACHE_DISP_SCID  16U

static inline uint32_t infiniti_dpu_pack_sys_cache_mode(uint32_t cur, bool enable, uint32_t scid, bool no_alloc)
{
    uint32_t val = cur;
    val = (val & ~INFINITI_DPU_SSPP_SYS_CACHE_RD_EN) | (enable ? INFINITI_DPU_SSPP_SYS_CACHE_RD_EN : 0U);
    val = (val & ~INFINITI_DPU_SSPP_SYS_CACHE_SCID_MASK) |
          ((enable ? (scid & 0x3FU) : 0U) << INFINITI_DPU_SSPP_SYS_CACHE_SCID_SHIFT);
    val = (val & ~INFINITI_DPU_SSPP_SYS_CACHE_NO_ALLOC) |
          ((enable && no_alloc) ? INFINITI_DPU_SSPP_SYS_CACHE_NO_ALLOC : 0U);
    return val;
}
#define INFINITI_DPU_SSPP_QOS_CTRL       0x28U
#define INFINITI_DPU_SSPP_DANGER_LUT     0x2CU
#define INFINITI_DPU_SSPP_SAFE_LUT       0x30U
#define INFINITI_DPU_SSPP_CREQ_LUT_0     0x34U
#define INFINITI_DPU_SSPP_CREQ_LUT_1     0x38U
#define INFINITI_DPU_QOS_CTRL_DANGER_SAFE_EN 0x00000001U
#define INFINITI_DPU_DANGER_LUT_VAL      0x0000FFFFU
#define INFINITI_DPU_SAFE_LUT_VAL        0x0000FF00U
#define INFINITI_DPU_CREQ_LUT_0_VAL      0x44556666U
#define INFINITI_DPU_CREQ_LUT_1_VAL      0x00112233U

#define INFINITI_DPU_REC0_OFF            0x1000U
#define INFINITI_DPU_REC_FORMAT          0x00U
#define INFINITI_DPU_REC_UNPACK          0x04U
#define INFINITI_DPU_REC_OP_MODE         0x08U
#define INFINITI_DPU_REC_SRC_SIZE        0x14U
#define INFINITI_DPU_REC_SRC_XY          0x18U
#define INFINITI_DPU_REC_OUT_SIZE        0x1CU
#define INFINITI_DPU_REC_OUT_XY          0x20U
#define INFINITI_DPU_REC_SRC0_ADDR       0x4CU
#define INFINITI_DPU_REC_SRC1_ADDR       0x50U
#define INFINITI_DPU_REC_SRC2_ADDR       0x54U
#define INFINITI_DPU_REC_SRC3_ADDR       0x58U
#define INFINITI_DPU_REC_YSTRIDE0        0x5CU
#define INFINITI_DPU_REC_YSTRIDE1        0x60U
#define INFINITI_DPU_REC_CUR_SRC0_ADDR   0x64U
#define INFINITI_DPU_REC_CUR_SRC2_ADDR   0x6CU
#define INFINITI_DPU_REC_CDP_CNTL        0x78U
#define INFINITI_DPU_REC_UBWC_STATIC_CTRL 0x90U
#define INFINITI_DPU_REC_META_ERROR_STATUS 0xCCU
#define INFINITI_DPU_REC_UBWC_ERROR_STATUS 0xD0U

#define INFINITI_DPU_CDP_CNTL_LINEAR     0x00000009U
#define INFINITI_DPU_CDP_CNTL_UBWC       0x0000000FU
#define INFINITI_DPU_UBWC_STATIC_CTRL_RGB8 0xC0000000U
#define INFINITI_DPU_UBWC_FORMAT_RGB8    0x800237FFU
#define INFINITI_DPU_UBWC_UNPACK_RGBA    0x03010002U
#define INFINITI_DPU_REC_OP_BWC_EN      (1U << 0)
#define INFINITI_DPU_REC_OP_PE_OVERRIDE (1U << 31)
#define INFINITI_DPU_UBWC_ERR_CLEAR      0x80000000U
#define INFINITI_DPU_UBWC_ERR_MASK       0x7FFFFFFFU

// INTF0..3 (MDSS + 0x18E000 + i * 0x1000; DSI0 command-mode panel is INTF1 = 0x18F000)
#define INFINITI_DPU_INTF_BASE           0x18E000U
#define INFINITI_DPU_INTF_STEP           0x1000U
#define INFINITI_DPU_INTF_COUNT          4U
#define INFINITI_DPU_INTF1_BASE          0x18F000U
#define INFINITI_DPU_INTF_TIMING_EN      0x000U
#define INFINITI_DPU_INTF_CONFIG         0x004U
#define INFINITI_DPU_INTF_MDP_FRAMES     0x0A4U
#define INFINITI_DPU_INTF_FRAMES         0x0ACU
#define INFINITI_DPU_INTF_LINE_COUNT     0x0B0U
#define INFINITI_DPU_INTF_INTR_EN        0x1C0U
#define INFINITI_DPU_INTF_INTR_ST        0x1C4U
#define INFINITI_DPU_INTF_INTR_CLR       0x1C8U
#define INFINITI_DPU_INTF_TEAR_EN        0x284U
#define INFINITI_DPU_INTF_TEAR_VSYNC     0x288U
#define INFINITI_DPU_INTF_TEAR_SYNC_H    0x28CU
#define INFINITI_DPU_INTF_TEAR_INIT      0x294U
#define INFINITI_DPU_INTF_TEAR_RDPTR     0x298U
#define INFINITI_DPU_INTF_TEAR_RD_IRQ    0x2A4U
#define INFINITI_DPU_INTF_TEAR_WR_IRQ    0x2A8U
#define INFINITI_DPU_INTF_TEAR_LINE      0x2B0U
#define INFINITI_DPU_INTF_TEAR_AUTOREF   0x2B4U
#define INFINITI_DPU_TEAR_AUTOREF_EN     (1U << 31)
#define INFINITI_DPU_TEAR_AUTOREF_DEFAULT 0x80000001U

// INTF_1_TEAR_INTR / INTF_2_TEAR_INTR on shared GICv3 SPI 83 (INTID 115, level-high)
#define INFINITI_DPU_MDSS_SPI            83U
#define INFINITI_DPU_MDSS_INTID          115U
#define INFINITI_DPU_TEAR_INTR_EN_OFF    0x0U
#define INFINITI_DPU_TEAR_INTR_ST_OFF    0x4U
#define INFINITI_DPU_TEAR_INTR_CLR_OFF   0x8U
#define INFINITI_DPU_INTF1_TEAR_INTR_EN  0x18F800U
#define INFINITI_DPU_INTF1_TEAR_INTR_ST  0x18F804U
#define INFINITI_DPU_INTF1_TEAR_INTR_CLR 0x18F808U
#define INFINITI_DPU_INTF2_TEAR_INTR_EN  0x190800U
#define INFINITI_DPU_INTF2_TEAR_INTR_ST  0x190804U
#define INFINITI_DPU_INTF2_TEAR_INTR_CLR 0x190808U

#define INFINITI_DPU_TEAR_IRQ_AR_DONE    (1U << 0)
#define INFINITI_DPU_TEAR_IRQ_WR_PTR     (1U << 1)
#define INFINITI_DPU_TEAR_IRQ_RD_PTR     (1U << 2)
#define INFINITI_DPU_TEAR_IRQ_TE_ASSERT  (1U << 3)

#define INFINITI_DPU_VSYNC_MODE_OFF       0U
#define INFINITI_DPU_VSYNC_MODE_RD_PTR    1U
#define INFINITI_DPU_VSYNC_MODE_AR_DONE   2U
#define INFINITI_DPU_VSYNC_MODE_TE_ASSERT 3U
#define INFINITI_DPU_VSYNC_MODE_WR_PTR    4U
#define INFINITI_DPU_VSYNC_STORM_LIMIT    64U

// Stray DSI0/DSI1 interrupt sanitization (only touched if MDSS_HW_INTR_STATUS reports DSI0/1)
#define INFINITI_DPU_DSI0_PA             0x09AC0000ULL
#define INFINITI_DPU_DSI1_PA             0x09AC3000ULL
#define INFINITI_DPU_DSI_SIZE            0x1000U
#define INFINITI_DPU_DSI_ERR_INT_MASK0   0x010CU
#define INFINITI_DPU_DSI_INT_CTRL        0x0110U
#define INFINITI_DPU_DSI_INT_CTRL_W1C    0x11555555U

// Apps SMMU (QSMMU-v500 @ 0x15000000, 1 MiB)
#define INFINITI_DPU_SMMU_PA             0x15000000ULL
#define INFINITI_DPU_SMMU_SIZE           0x00100000U
#define INFINITI_DPU_SMMU_GR0_SACR       0x010U
#define INFINITI_DPU_SMMU_SACR_CACHE_LOCK (1U << 26)
#define INFINITI_DPU_SMMU_CB_ACTLR_VAL   1U
#define INFINITI_DPU_SMMU_SID            0x800U
#define INFINITI_DPU_SMMU_SID_ALT        0x802U
#define INFINITI_DPU_SMMU_ASID           0x2DU
#define INFINITI_DPU_SMMU_CBA2R_VA64     0x00000001U
#define INFINITI_DPU_SMMU_CBAR_S1_BYP    0x0001F300U
#define INFINITI_DPU_SMMU_TCR_64GB       (28U | (1U << 8) | (1U << 10) | (3U << 12) | (1U << 23))
#define INFINITI_DPU_SMMU_MAIR0          (0x44U | (0xFFU << 8) | (0x04U << 16) | (0xF4U << 24))
#define INFINITI_DPU_SMMU_SCTLR_ON       ((1U << 12) | (1U << 5) | (1U << 2) | (1U << 1) | (1U << 0))
#define INFINITI_DPU_SMMU_FSR_FAULT      (0x1FEU | (1U << 30) | (1U << 31))

#define INFINITI_DPU_SMMU_CB_SCTLR       0x000U
#define INFINITI_DPU_SMMU_CB_ACTLR       0x004U
#define INFINITI_DPU_SMMU_CB_TCR2        0x010U
#define INFINITI_DPU_SMMU_CB_TTBR0_LO    0x020U
#define INFINITI_DPU_SMMU_CB_TTBR0_HI    0x024U
#define INFINITI_DPU_SMMU_CB_TTBR1_LO    0x028U
#define INFINITI_DPU_SMMU_CB_TTBR1_HI    0x02CU
#define INFINITI_DPU_SMMU_CB_TCR         0x030U
#define INFINITI_DPU_SMMU_CB_MAIR0       0x038U
#define INFINITI_DPU_SMMU_CB_MAIR1       0x03CU
#define INFINITI_DPU_SMMU_CB_FSR         0x058U
#define INFINITI_DPU_SMMU_CB_FAR_LO      0x060U
#define INFINITI_DPU_SMMU_CB_FAR_HI      0x064U
#define INFINITI_DPU_SMMU_CB_FSYNR0      0x068U
#define INFINITI_DPU_SMMU_CB_FSYNR1      0x06CU
// SM8850 arm-smmu.h, GR1 starts at the validated 4 KiB register page.
#define INFINITI_DPU_SMMU_CBFRSYNRA(cb)  (0x1000U + 0x400U + (cb) * 4U)
#define INFINITI_DPU_SMMU_CB_TLBIASID    0x610U
#define INFINITI_DPU_SMMU_CB_TLBSYNC     0x7F0U
#define INFINITI_DPU_SMMU_CB_TLBSTATUS   0x7F4U
// Strictly forbidden on SM8850 QSMMU-v500: NEVER write CB_TLBIALL (0x618)!

// 4 x 32 MiB Read-Only Swap Slots at IOVA 0x80000000..0x87FFFFFF
// plus exact L2 -> L3 Read-Only identity pages for [panel_pa, panel_pa + panel_bytes)
// (up to 16 L3 tables = 30..32 MiB, covering PLK110's 14.1 MiB / 7 L3 tables with margin).
#define INFINITI_DPU_SLOT_BASE           0x80000000U
#define INFINITI_DPU_SLOT_COUNT          4U
#define INFINITI_DPU_SLOT_BYTES          (32U << 20)
#define INFINITI_DPU_SLOT_PAGES          (INFINITI_DPU_SLOT_BYTES / 0x1000U)
#define INFINITI_DPU_SLOT_L3_PER_SLOT    (INFINITI_DPU_SLOT_BYTES >> 21)
#define INFINITI_DPU_PANEL_MAX_L3_PAGES  16U
#define INFINITI_DPU_PT_L1_PAGE          0U
#define INFINITI_DPU_PT_L2_SLOTS_PAGE    1U
#define INFINITI_DPU_PT_L2_PANEL_PAGE    2U
#define INFINITI_DPU_PT_L3_FIRST_PAGE    3U
#define INFINITI_DPU_PT_PANEL_L3_FIRST   (INFINITI_DPU_PT_L3_FIRST_PAGE + INFINITI_DPU_SLOT_COUNT * INFINITI_DPU_SLOT_L3_PER_SLOT)
#define INFINITI_DPU_PT_TOTAL_PAGES      (INFINITI_DPU_PT_PANEL_L3_FIRST + INFINITI_DPU_PANEL_MAX_L3_PAGES)

// AArch64 4 KiB Stage-1 Leaf Descriptor (used for both UEFI splash identity range and swap slots):
//   valid|page (0b11), AttrIndx=0 (Normal-NC / WCOMB), AP=11 (RO any EL),
//   SH=2 (Outer Shareable), AF=1, nG=1, UXN|PXN=3.
//   NEVER map a 1 GiB RW L1 block for UEFI splash — DPU must only read exact panel/slot pages.
#define INFINITI_DPU_PTE_L3_RO_ATTR \
    (0x3ULL | (3ULL << 6) | (2ULL << 8) | (1ULL << 10) | (1ULL << 11) | (3ULL << 53))

struct InfinitiDpuSsppDesc {
    const char *name;
    uint32_t base;      // MDSS offset of SSPP common block
    uint32_t rec0;      // MDSS offset of REC0 (base + 0x1000)
    uint32_t flush_bit; // Bit index in CTL_FLUSH (+0x18)
    uint32_t fetch_bit; // Bit index in CTL_FETCH_PIPE_ACTIVE (+0xFC)
};

static inline const struct InfinitiDpuSsppDesc *infiniti_dpu_sspp_table(void)
{
    static const struct InfinitiDpuSsppDesc kTable[INFINITI_DPU_SSPP_COUNT] = {
        { "vig0", 0x2C000U, 0x2D000U,  0U, 16U },
        { "vig1", 0x35000U, 0x36000U,  1U, 17U },
        { "vig2", 0x3E000U, 0x3F000U,  2U, 18U },
        { "vig3", 0x47000U, 0x48000U, 18U, 19U },
        { "dma0", 0x98000U, 0x99000U, 11U,  0U },
        { "dma1", 0xA1000U, 0xA2000U, 12U,  1U },
        { "dma2", 0xAA000U, 0xAB000U, 24U,  2U },
        { "dma3", 0xB3000U, 0xB4000U, 25U,  3U },
        { "dma4", 0xBC000U, 0xBD000U, 13U,  4U },
        { "dma5", 0xC5000U, 0xC6000U, 14U,  5U },
    };
    return kTable;
}

struct InfinitiDpuPipeSample {
    uint32_t addr;
    uint32_t cur_addr;
    uint32_t stride;
    uint32_t src_size;
    uint32_t src_xy;
    uint32_t out_size;
    uint32_t fmt;
};

struct InfinitiDpuUbwcParams {
    uint32_t pixelOffset;
    uint32_t pixelPitch;
    uint32_t metaPitch;
    uint32_t totalBytes;
};

static inline bool infiniti_dpu_ubwc_hw_ver_ok(uint32_t ver)
{
    return (ver >> 28) == 6U;
}

static inline bool infiniti_dpu_ubwc_decoder_matches(uint32_t ver, uint32_t static_config,
                                                     uint32_t ctrl2, uint32_t prediction)
{
    return infiniti_dpu_ubwc_hw_ver_ok(ver) &&
           static_config == INFINITI_DPU_UBWC_STATIC_VAL &&
           ctrl2 == INFINITI_DPU_UBWC_CTRL_2_VAL &&
           prediction == INFINITI_DPU_UBWC_PRED_MODE_VAL;
}

static inline uint32_t infiniti_dpu_sacr_clear_cache_lock(uint32_t sacr)
{
    return sacr & ~INFINITI_DPU_SMMU_SACR_CACHE_LOCK;
}

static inline uint32_t infiniti_dpu_pack_ystride0(uint32_t pixel_pitch, uint32_t meta_pitch)
{
    return (pixel_pitch & 0xFFFFU) | ((meta_pitch & 0xFFFFU) << 16);
}

// Only the full-panel RGBA8 FDL layout has matching producer and SSPP setup.
// The metadata plane covers 16x4 blocks. Its pitch and height are rounded to
// 64 bytes and 16 rows. Tiled RGB data uses 256-byte pitch and 16-row alignment.
static inline bool infiniti_dpu_validate_ubwc_params(uint32_t pixel_offset, uint32_t pixel_pitch,
                                                     uint32_t meta_pitch, uint32_t total_bytes)
{
    return pixel_offset == 0x16000U && pixel_pitch == 0x1400U &&
           meta_pitch == 0x80U && total_bytes == 0xDAE000U;
}

static inline bool infiniti_dpu_ubwc_covers_mapping(const struct InfinitiDpuUbwcParams *params,
                                                    uint32_t mapped_pages)
{
    return params && infiniti_dpu_validate_ubwc_params(params->pixelOffset, params->pixelPitch,
                                                      params->metaPitch, params->totalBytes) &&
           mapped_pages >= params->totalBytes / 4096U && mapped_pages <= INFINITI_DPU_SLOT_PAGES;
}

static inline bool infiniti_dpu_ubwc_fenced(bool valid, uint16_t flags, uint32_t producer,
                                            uint32_t submitted)
{
    // The writer index matches all three mapped pages and the current epoch.
    // An incomplete manifest or a recovery epoch change invalidates that match.
    return valid && producer && submitted && !(flags & ((1U << 0) | (1U << 4))) &&
           submitted - producer < 256U;
}

static inline bool infiniti_dpu_ubwc_claim_check(uint32_t last_epoch, uint32_t last_producer,
                                                 uint32_t epoch, uint32_t producer)
{
    return producer != 0U &&
           (last_epoch != epoch || last_producer == 0U ||
            (int32_t)(producer - last_producer) >= 0);
}

static inline bool infiniti_dpu_ubwc_matches_claimed_check(uint32_t last_epoch, uint32_t last_producer,
                                                           uint32_t epoch, uint32_t producer)
{
    return producer != 0U && last_producer != 0U &&
           last_epoch == epoch && last_producer == producer;
}

static inline uint32_t infiniti_dpu_ubwc_flip_src0_iova(uint32_t slot_iova,
                                                        const struct InfinitiDpuUbwcParams *ubwc)
{
    return ubwc ? (slot_iova + ubwc->pixelOffset) : slot_iova;
}

struct InfinitiDpuMatchedPipes {
    uint32_t count;
    uint32_t indices[INFINITI_DPU_SSPP_COUNT];
    uint32_t base_offs[INFINITI_DPU_SSPP_COUNT];
    uint32_t rec0_offs[INFINITI_DPU_SSPP_COUNT];
    uint32_t pipe_flush_mask;
    uint32_t fetch_active_mask;
};

// Dynamically discover all active SSPP REC0 pipes fetching panel_pa and verify exact
// non-overlapping horizontal strip coverage of [0, width) x [0, height) at stride.
static inline bool infiniti_dpu_match_pipes(const struct InfinitiDpuPipeSample samples[INFINITI_DPU_SSPP_COUNT],
                                            uint32_t panel_pa, uint32_t width, uint32_t height, uint32_t stride,
                                            struct InfinitiDpuMatchedPipes *out)
{
    if (!samples || !out || !panel_pa || !width || !height || !stride || (stride & ~0xFFFFU) != 0U) {
        return false;
    }
    const struct InfinitiDpuSsppDesc *table = infiniti_dpu_sspp_table();
    uint32_t count = 0U;
    uint32_t idxs[INFINITI_DPU_SSPP_COUNT];
    uint32_t rxs[INFINITI_DPU_SSPP_COUNT];
    uint32_t rws[INFINITI_DPU_SSPP_COUNT];

    for (uint32_t i = 0U; i < INFINITI_DPU_SSPP_COUNT; ++i) {
        const struct InfinitiDpuPipeSample *s = &samples[i];
        if (s->addr != panel_pa || s->src_size == 0U || s->src_size == 0xFFFFFFFFU) {
            continue;
        }
        if ((s->stride & 0xFFFFU) != stride) {
            return false;
        }
        const uint32_t rw = s->src_size & 0xFFFFU;
        const uint32_t rh = s->src_size >> 16;
        const uint32_t rx = s->src_xy & 0xFFFFU;
        const uint32_t ry = s->src_xy >> 16;
        if (rh != height || ry != 0U || rw == 0U || rx > width || rw > width - rx) {
            return false;
        }
        idxs[count] = i;
        rxs[count]  = rx;
        rws[count]  = rw;
        ++count;
    }
    if (count == 0U) {
        return false;
    }

    // Insertion-sort matched pipes by source X offset for deterministic strip verification.
    for (uint32_t i = 1U; i < count; ++i) {
        const uint32_t ki = idxs[i];
        const uint32_t kx = rxs[i];
        const uint32_t kw = rws[i];
        uint32_t j = i;
        while (j > 0U && rxs[j - 1U] > kx) {
            idxs[j] = idxs[j - 1U];
            rxs[j]  = rxs[j - 1U];
            rws[j]  = rws[j - 1U];
            --j;
        }
        idxs[j] = ki;
        rxs[j]  = kx;
        rws[j]  = kw;
    }

    uint32_t covered = 0U;
    uint32_t flush_mask = 0U;
    uint32_t fetch_mask = 0U;
    for (uint32_t i = 0U; i < count; ++i) {
        if (rxs[i] != covered) {
            return false;
        }
        covered += rws[i];
        const uint32_t p = idxs[i];
        out->indices[i]   = p;
        out->base_offs[i] = table[p].base;
        out->rec0_offs[i] = table[p].rec0;
        flush_mask |= (1U << table[p].flush_bit);
        fetch_mask |= (1U << table[p].fetch_bit);
    }
    if (covered != width) {
        return false;
    }
    out->count             = count;
    out->pipe_flush_mask   = flush_mask;
    out->fetch_active_mask = fetch_mask;
    return true;
}

struct InfinitiDpuCtlSample {
    uint32_t layer0;
    uint32_t layer1;
    uint32_t top;
    uint32_t flush;
    uint32_t intf_active;
    uint32_t fetch_active;
};

static inline int infiniti_dpu_pick_active_ctl(const struct InfinitiDpuCtlSample ctls[INFINITI_DPU_CTL_COUNT],
                                               uint32_t fetch_mask, int intf_idx)
{
    if (!ctls) {
        return -1;
    }
    const uint32_t intf_bit = (intf_idx >= 0 && intf_idx < 32) ? (1U << (unsigned)intf_idx) : 0U;

    // Pass 1: unique CTL owning both the active INTF and every matched fetch pipe.
    if (fetch_mask != 0U) {
        int picked = -1;
        for (uint32_t c = 0U; c < INFINITI_DPU_CTL_COUNT; ++c) {
            const uint32_t ia = ctls[c].intf_active;
            const uint32_t fa = ctls[c].fetch_active;
            if (ia == 0U || ia == 0xFFFFFFFFU || fa == 0xFFFFFFFFU) {
                continue;
            }
            if (intf_bit != 0U && (ia & intf_bit) == 0U) {
                continue;
            }
            if ((fa & fetch_mask) == fetch_mask) {
                if (picked >= 0) {
                    return -1;
                }
                picked = (int)c;
            }
        }
        if (picked >= 0) {
            return picked;
        }
    }

    // Pass 2: unique CTL driving the active INTF with any non-zero fetch_active.
    if (intf_bit != 0U) {
        int picked = -1;
        for (uint32_t c = 0U; c < INFINITI_DPU_CTL_COUNT; ++c) {
            const uint32_t ia = ctls[c].intf_active;
            const uint32_t fa = ctls[c].fetch_active;
            if (ia == 0xFFFFFFFFU || fa == 0U || fa == 0xFFFFFFFFU) {
                continue;
            }
            if ((ia & intf_bit) != 0U) {
                if (picked >= 0) {
                    return -1;
                }
                picked = (int)c;
            }
        }
        return picked;
    }
    return -1;
}

static inline uint32_t infiniti_dpu_find_smr_bank(const uint32_t *smrs, const uint32_t *s2crs,
                                                  uint32_t nsmr, uint32_t ncb, bool exids, uint32_t sid,
                                                  uint32_t *smr_idx_out, uint32_t *s2cr_out)
{
    if (!smrs || !s2crs || nsmr == 0U || ncb == 0U) {
        return ~0U;
    }
    const uint32_t sid_mask = exids ? 0xFFFFU : 0x7FFFU;
    uint32_t found_idx = ~0U;
    uint32_t found_s2cr = 0U;

    for (uint32_t i = 0U; i < nsmr; ++i) {
        const uint32_t smr  = smrs[i];
        const uint32_t s2cr = s2crs[i];
        const bool valid = exids ? ((s2cr & (1U << 10)) != 0U) : ((smr & (1U << 31)) != 0U);
        if (!valid) {
            continue;
        }
        const uint32_t id   = smr & sid_mask;
        const uint32_t mask = (smr >> 16) & sid_mask;
        if (((sid ^ id) & ~mask & sid_mask) == 0U) {
            if (found_idx != ~0U) {
                return ~0U; // Ambiguous duplicate SMR
            }
            found_idx  = i;
            found_s2cr = s2cr;
        }
    }
    if (found_idx == ~0U) {
        return ~0U;
    }
    if (((found_s2cr >> 16) & 3U) != 0U) {
        return ~0U; // Must be translating S2CR (TYPE == 0)
    }
    const uint32_t bank = found_s2cr & 0xFFU;
    if (bank >= ncb) {
        return ~0U;
    }
    if (smr_idx_out) *smr_idx_out = found_idx;
    if (s2cr_out)    *s2cr_out    = found_s2cr;
    return bank;
}

// Select highest unused context bank strictly below (ncb - 1) (reserving bank 0 for UFS
// and bank ncb-1 for InfinitiVideoProbe), not referenced by any valid translating S2CR,
// disabled (SCTLR.M == 0; PLK110 disabled reset value is 0xe0, NOT 0!), and inside MMIO.
// Pass 1 prefers a bank with TTBR0 == 0; Pass 2 falls back to any disabled unreferenced
// bank (matching InfinitiVideoProbe and InfinitiUsbXdci on SM8850 QSMMU-v500, where
// unused banks carry non-zero reset/stale TTBR0 while SCTLR.M == 0).
static inline uint32_t infiniti_dpu_pick_free_bank(const uint32_t *smrs, const uint32_t *s2crs,
                                                   uint32_t nsmr, const uint32_t *sctlrs,
                                                   const uint64_t *ttbr0s, uint32_t ncb,
                                                   bool exids, uint32_t cb_base, uint32_t page_size,
                                                   uint32_t smmu_size)
{
    if (!smrs || !s2crs || !sctlrs || !ttbr0s || ncb < 3U || ncb > 128U || page_size < 0x1000U) {
        return ~0U;
    }
    bool used[128];
    for (uint32_t b = 0U; b < 128U; ++b) {
        used[b] = false;
    }
    used[0] = true; // Bank 0 reserved (UFS / low boot context)
    for (uint32_t i = 0U; i < nsmr; ++i) {
        const uint32_t smr  = smrs[i];
        const uint32_t s2cr = s2crs[i];
        const bool valid = exids ? ((s2cr & (1U << 10)) != 0U) : ((smr & (1U << 31)) != 0U);
        if (!valid) {
            continue;
        }
        if (((s2cr >> 16) & 3U) == 0U) {
            const uint32_t bank = s2cr & 0xFFU;
            if (bank < ncb) {
                used[bank] = true;
            }
        }
    }
    for (uint32_t pass = 0U; pass < 2U; ++pass) {
        for (uint32_t b = ncb - 2U; b >= 1U; --b) {
            const uint64_t cb_off = (uint64_t)cb_base + (uint64_t)b * (uint64_t)page_size;
            if (cb_off + 0x800ULL > (uint64_t)smmu_size) {
                continue;
            }
            if (used[b] || sctlrs[b] == 0xFFFFFFFFU || (sctlrs[b] & 1U) != 0U) {
                continue;
            }
            if (pass == 0U && ttbr0s[b] != 0ULL) {
                continue;
            }
            return b;
        }
    }
    return ~0U;
}

// Allocate a non-zero ASID not present in any CB's TTBR0_HI[31:16] or TTBR1_HI[31:16].
// Prefers `preferred` (e.g. 0x2D), incrementing sequentially on collision. Searches 8-bit
// ASIDs (1..255) first (also avoiding low-byte alias with 16-bit ASIDs), then 0x0100..0xFFFF.
static inline uint16_t infiniti_dpu_pick_free_asid(const uint64_t *ttbr0s, const uint64_t *ttbr1s,
                                                   uint32_t ncb, uint16_t preferred)
{
    const uint16_t start8 = (preferred != 0U && preferred <= 0xFFU) ? preferred : 1U;
    const uint32_t limit = (ncb > 128U) ? 128U : ncb;
    if (!ttbr0s && !ttbr1s) {
        return (preferred != 0U) ? preferred : 1U;
    }

    // Pass 0: if caller asked for a 16-bit preferred ASID (> 0xFF), try it first.
    if (preferred > 0xFFU) {
        bool clash = false;
        for (uint32_t b = 0U; b < limit; ++b) {
            const uint16_t a0 = ttbr0s ? (uint16_t)((ttbr0s[b] >> 48) & 0xFFFFU) : 0U;
            const uint16_t a1 = ttbr1s ? (uint16_t)((ttbr1s[b] >> 48) & 0xFFFFU) : 0U;
            if ((a0 != 0U && a0 == preferred) || (a1 != 0U && a1 == preferred)) {
                clash = true;
                break;
            }
        }
        if (!clash) {
            return preferred;
        }
    }

    // Pass 1: 8-bit ASIDs (1..255), avoiding both full 16-bit and low-byte collisions.
    uint16_t cand = start8;
    for (uint32_t step = 0U; step < 255U; ++step) {
        bool clash = false;
        for (uint32_t b = 0U; b < limit; ++b) {
            const uint16_t a0 = ttbr0s ? (uint16_t)((ttbr0s[b] >> 48) & 0xFFFFU) : 0U;
            const uint16_t a1 = ttbr1s ? (uint16_t)((ttbr1s[b] >> 48) & 0xFFFFU) : 0U;
            if ((a0 != 0U && (a0 == cand || (a0 & 0xFFU) == cand)) ||
                (a1 != 0U && (a1 == cand || (a1 & 0xFFU) == cand))) {
                clash = true;
                break;
            }
        }
        if (!clash) {
            return cand;
        }
        cand = (cand == 0xFFU) ? 1U : (uint16_t)(cand + 1U);
    }

    // Pass 2: 16-bit ASIDs (0x0100..0xFFFF) if all 255 8-bit values are occupied.
    uint16_t cand16 = (preferred > 0xFFU) ? preferred : 0x0100U;
    for (uint32_t step = 0U; step < (0xFFFFU - 0x0100U + 1U); ++step) {
        bool clash = false;
        for (uint32_t b = 0U; b < limit; ++b) {
            const uint16_t a0 = ttbr0s ? (uint16_t)((ttbr0s[b] >> 48) & 0xFFFFU) : 0U;
            const uint16_t a1 = ttbr1s ? (uint16_t)((ttbr1s[b] >> 48) & 0xFFFFU) : 0U;
            if ((a0 != 0U && a0 == cand16) || (a1 != 0U && a1 == cand16)) {
                clash = true;
                break;
            }
        }
        if (!clash) {
            return cand16;
        }
        cand16 = (cand16 == 0xFFFFU) ? 0x0100U : (uint16_t)(cand16 + 1U);
    }
    return 0U;
}

static inline uint32_t infiniti_dpu_pt_total_pages(void)
{
    return INFINITI_DPU_PT_TOTAL_PAGES;
}

static inline bool infiniti_dpu_pt_init_tables(uint64_t *pt_va, uint64_t pt_pa,
                                               uint32_t panel_pa, uint64_t panel_bytes,
                                               uint64_t pa_limit)
{
    if (!pt_va || pt_pa == 0ULL || (pt_pa & 0xFFFULL) != 0ULL || pa_limit < (1ULL << 32)) {
        return false;
    }
    const uint64_t pt_bytes = (uint64_t)INFINITI_DPU_PT_TOTAL_PAGES * 0x1000ULL;
    if (pt_pa > pa_limit || pt_bytes > pa_limit - pt_pa) {
        return false;
    }
    if (panel_pa == 0U || (panel_pa & 0xFFFU) != 0U || panel_bytes == 0ULL || panel_bytes > 0x40000000ULL) {
        return false;
    }
    const uint64_t panel_pages = (panel_bytes + 0xFFFULL) >> 12;
    const uint64_t panel_mapped_bytes = panel_pages << 12;
    const uint64_t panel_end = (uint64_t)panel_pa + panel_mapped_bytes;
    if (panel_end > 0x100000000ULL || panel_end > pa_limit) {
        return false; // Panel identity IOVA must stay within 32-bit IOVA and OAS
    }
    const uint32_t slot_l1      = INFINITI_DPU_SLOT_BASE >> 30;
    const uint32_t panel_l1     = panel_pa >> 30;
    const uint32_t panel_end_l1 = (uint32_t)((panel_end - 1ULL) >> 30);
    if (panel_l1 == slot_l1 || panel_end_l1 != panel_l1) {
        return false; // Panel must stay in a single 1 GiB L1 table distinct from swap slots
    }
    const uint32_t first_l2 = (panel_pa >> 21) & 0x1FFU;
    const uint32_t last_l2  = (uint32_t)(((panel_end - 1ULL) >> 21) & 0x1FFU);
    const uint32_t panel_l3_count = last_l2 - first_l2 + 1U;
    if (panel_l3_count == 0U || panel_l3_count > INFINITI_DPU_PANEL_MAX_L3_PAGES) {
        return false;
    }

    for (size_t i = 0U; i < (size_t)INFINITI_DPU_PT_TOTAL_PAGES * 512U; ++i) {
        pt_va[i] = 0ULL;
    }

    uint64_t *l1       = pt_va + (size_t)INFINITI_DPU_PT_L1_PAGE * 512U;
    uint64_t *l2_slots = pt_va + (size_t)INFINITI_DPU_PT_L2_SLOTS_PAGE * 512U;
    uint64_t *l2_panel = pt_va + (size_t)INFINITI_DPU_PT_L2_PANEL_PAGE * 512U;

    // L1[2] -> L2 table for 0x80000000..0xBFFFFFFF (4 x 32 MiB RO swap slots)
    l1[slot_l1]  = (pt_pa + (uint64_t)INFINITI_DPU_PT_L2_SLOTS_PAGE * 0x1000ULL) | 0x3ULL;

    // L1[panel_pa >> 30] -> L2 table -> exact L3 RO pages for [panel_pa, panel_end)
    l1[panel_l1] = (pt_pa + (uint64_t)INFINITI_DPU_PT_L2_PANEL_PAGE * 0x1000ULL) | 0x3ULL;

    // L2_SLOTS[0..63] -> 64 consecutive L3 tables (16 per 32 MiB slot)
    const uint32_t total_l3 = INFINITI_DPU_SLOT_COUNT * INFINITI_DPU_SLOT_L3_PER_SLOT;
    const uint32_t base_l2_idx = (INFINITI_DPU_SLOT_BASE >> 21) & 0x1FFU;
    for (uint32_t k = 0U; k < total_l3; ++k) {
        const uint64_t l3_pa = pt_pa + (uint64_t)(INFINITI_DPU_PT_L3_FIRST_PAGE + k) * 0x1000ULL;
        l2_slots[base_l2_idx + k] = l3_pa | 0x3ULL;
    }

    // L2_PANEL[first_l2..last_l2] -> panel_l3_count L3 tables covering exact splash pages RO
    for (uint32_t k = 0U; k < panel_l3_count; ++k) {
        const uint64_t l3_pa = pt_pa + (uint64_t)(INFINITI_DPU_PT_PANEL_L3_FIRST + k) * 0x1000ULL;
        l2_panel[first_l2 + k] = l3_pa | 0x3ULL;
    }
    for (uint64_t p = 0ULL; p < panel_pages; ++p) {
        const uint64_t pa = (uint64_t)panel_pa + (p << 12);
        const uint32_t l2_idx  = (uint32_t)((pa >> 21) & 0x1FFU);
        const uint32_t l3_idx  = (uint32_t)((pa >> 12) & 0x1FFU);
        const uint32_t tbl_idx = l2_idx - first_l2;
        uint64_t *l3 = pt_va + (size_t)(INFINITI_DPU_PT_PANEL_L3_FIRST + tbl_idx) * 512U;
        l3[l3_idx] = (pa & 0x0000FFFFFFFFF000ULL) | INFINITI_DPU_PTE_L3_RO_ATTR;
    }
    return true;
}

// Determine whether INTF frame counter is actively ticking and which register to read:
// - Video mode (TIMING_EN != 0 and != 0xFFFFFFFF): active via INTF_FRAMES (*use_mdp_frames_out = false).
// - Command mode (TIMING_EN == 0): active via INTF_MDP_FRAMES (*use_mdp_frames_out = true) only when
//   bit 31 of INTF_CONFIG or INTF_TEAR_AUTOREF is set and neither register reads 0xFFFFFFFF.
// - Command mode without auto-refresh or abnormal MMIO (0xFFFFFFFF): inactive (false).
static inline bool infiniti_dpu_intf_fc_active(uint32_t timing_en,
                                               uint32_t intf_cfg,
                                               uint32_t tear_autoref,
                                               bool *use_mdp_frames_out)
{
    if (use_mdp_frames_out) {
        *use_mdp_frames_out = false;
    }
    if (timing_en == 0xFFFFFFFFU) {
        return false;
    }
    if (timing_en != 0U) {
        return true;
    }
    if (intf_cfg == 0xFFFFFFFFU || tear_autoref == 0xFFFFFFFFU) {
        return false;
    }
    if (((intf_cfg | tear_autoref) & (1U << 31)) != 0U) {
        if (use_mdp_frames_out) {
            *use_mdp_frames_out = true;
        }
        return true;
    }
    return false;
}

// Determine whether a 32 MiB swap slot [slot_iova, slot_iova + INFINITI_DPU_SLOT_BYTES)
// may still be referenced by DPU13 hardware (REC0 SRC0_ADDR, live REC0 CUR_SRC0_ADDR,
// pending CTL_FLUSH on a retiring slot, or INTF_MDP_FRAMES not yet advanced past retire_fc
// while a command-mode retiring slot drains through INTF1).
// When require_fc_when_cur_valid is false (latch confirmation), readable CUR_SRC0_ADDR on all
// pipes that have left slot_iova confirms latch immediately without waiting an extra frame for
// cur_fc != retire_fc; unreadable CUR_SRC0_ADDR (0 or 0xFFFFFFFF) still falls back to frame count.
static inline bool infiniti_dpu_slot_hw_busy_planes(uint32_t slot_iova,
                                                    const uint32_t *src_addrs,
                                                    const uint32_t *cur_addrs,
                                                    const uint32_t *src2_addrs,
                                                    const uint32_t *cur2_addrs,
                                                    uint32_t pipe_count,
                                                    bool flush_pending,
                                                    bool slot_retiring,
                                                    bool has_intf_fc,
                                                    uint32_t retire_fc,
                                                    uint32_t cur_fc,
                                                    bool require_fc_when_cur_valid)
{
    if (slot_iova == 0U) {
        return false;
    }
    const uint64_t lo = (uint64_t)slot_iova;
    const uint64_t hi = lo + (uint64_t)INFINITI_DPU_SLOT_BYTES;
    bool all_cur_valid = (cur_addrs != NULL && pipe_count > 0U);
    for (uint32_t p = 0U; p < pipe_count; ++p) {
        const uint64_t s = src_addrs ? (uint64_t)src_addrs[p] : 0ULL;
        const uint32_t c32 = cur_addrs ? cur_addrs[p] : 0U;
        const uint64_t c = (uint64_t)c32;
        const uint32_t c2_32 = cur2_addrs ? cur2_addrs[p] : 0U;
        const uint64_t s2 = src2_addrs ? (uint64_t)src2_addrs[p] : 0ULL;
        const uint64_t c2 = (uint64_t)c2_32;
        if ((s >= lo && s < hi) || (c >= lo && c < hi) ||
            (s2 >= lo && s2 < hi) || (c2 >= lo && c2 < hi)) {
            return true;
        }
        if (c32 == 0U || c32 == 0xFFFFFFFFU ||
            (src2_addrs != NULL && cur2_addrs != NULL &&
             (c2_32 == 0xFFFFFFFFU || (s2 != 0ULL && c2_32 == 0U)))) {
            all_cur_valid = false;
        }
    }
    if (slot_retiring) {
        if (flush_pending) {
            return true;
        }
        if (has_intf_fc && cur_fc == retire_fc && (require_fc_when_cur_valid || !all_cur_valid)) {
            return true;
        }
    }
    return false;
}

static inline bool infiniti_dpu_slot_hw_busy_ex(uint32_t slot_iova,
                                                const uint32_t *src_addrs,
                                                const uint32_t *cur_addrs,
                                                uint32_t pipe_count,
                                                bool flush_pending,
                                                bool slot_retiring,
                                                bool has_intf_fc,
                                                uint32_t retire_fc,
                                                uint32_t cur_fc,
                                                bool require_fc_when_cur_valid)
{
    return infiniti_dpu_slot_hw_busy_planes(slot_iova, src_addrs, cur_addrs, NULL, NULL,
                                            pipe_count, flush_pending, slot_retiring,
                                            has_intf_fc, retire_fc, cur_fc,
                                            require_fc_when_cur_valid);
}

static inline bool infiniti_dpu_slot_hw_busy(uint32_t slot_iova,
                                             const uint32_t *src_addrs,
                                             const uint32_t *cur_addrs,
                                             uint32_t pipe_count,
                                             bool flush_pending,
                                             bool slot_retiring,
                                             bool has_intf_fc,
                                             uint32_t retire_fc,
                                             uint32_t cur_fc)
{
    return infiniti_dpu_slot_hw_busy_ex(slot_iova, src_addrs, cur_addrs, pipe_count,
                                        flush_pending, slot_retiring, has_intf_fc,
                                        retire_fc, cur_fc, true);
}

static inline uint32_t infiniti_dpu_pt_map_slot(uint64_t *pt_va, unsigned slot,
                                                const uint64_t *pages, unsigned count,
                                                uint64_t pa_limit)
{
    if (!pt_va || !pages || slot >= INFINITI_DPU_SLOT_COUNT ||
        count == 0U || count > INFINITI_DPU_SLOT_PAGES || pa_limit < (1ULL << 32)) {
        return 0U;
    }
    for (unsigned i = 0U; i < count; ++i) {
        if (pages[i] == 0ULL || (pages[i] & 0xFFFULL) != 0ULL || pages[i] >= pa_limit) {
            return 0U;
        }
    }
    const size_t l3_page = (size_t)INFINITI_DPU_PT_L3_FIRST_PAGE +
                           (size_t)slot * (size_t)INFINITI_DPU_SLOT_L3_PER_SLOT;
    uint64_t *l3 = pt_va + l3_page * 512U;
    for (unsigned i = 0U; i < count; ++i) {
        __atomic_store_n(&l3[i], (pages[i] & 0x0000FFFFFFFFF000ULL) | INFINITI_DPU_PTE_L3_RO_ATTR, __ATOMIC_RELAXED);
    }
    for (unsigned i = count; i < INFINITI_DPU_SLOT_PAGES; ++i) {
        __atomic_store_n(&l3[i], 0ULL, __ATOMIC_RELAXED);
    }
    __atomic_thread_fence(__ATOMIC_RELEASE);
    return INFINITI_DPU_SLOT_BASE + (uint32_t)slot * INFINITI_DPU_SLOT_BYTES;
}

// Return the contiguous 8192-entry AArch64 Stage-1 L3 PTE array for a swap slot base IOVA,
// or NULL for non-slot / unaligned / out-of-range IOVAs.
static inline const uint64_t *infiniti_dpu_pt_slot_l3_leaves(const uint64_t *pt_va, uint32_t iova)
{
    if (!pt_va || iova < INFINITI_DPU_SLOT_BASE) {
        return NULL;
    }
    const uint64_t off = (uint64_t)iova - (uint64_t)INFINITI_DPU_SLOT_BASE;
    if ((off % (uint64_t)INFINITI_DPU_SLOT_BYTES) != 0ULL) {
        return NULL;
    }
    const uint64_t slot = off / (uint64_t)INFINITI_DPU_SLOT_BYTES;
    if (slot >= (uint64_t)INFINITI_DPU_SLOT_COUNT) {
        return NULL;
    }
    const size_t l3_page = (size_t)INFINITI_DPU_PT_L3_FIRST_PAGE +
                           (size_t)slot * (size_t)INFINITI_DPU_SLOT_L3_PER_SLOT;
    return pt_va + l3_page * 512U;
}

// --- Lock-free DPU13 <-> Adreno740 live scanout write-protection helpers ---
// Packed 64-bit atomic slot retire state:
//   [31:0]  retire_frame  (INTF_MDP_FRAMES / INTF_FRAMES snapshot at flip-away)
//   [32]    retire_valid  (1 while slot is draining through DPU/INTF after flip-away)
//   [33]    retire_has_fc (1 if INTF frame counter was active at flip-away)
//   [63:34] monotonic 30-bit generation (prevents stale CAS clear from clobbering a new retire)
#define INFINITI_DPU_RETIRE_VALID_BIT   (1ULL << 32)
#define INFINITI_DPU_RETIRE_HAS_FC_BIT  (1ULL << 33)
#define INFINITI_DPU_RETIRE_GEN_SHIFT   34U
#define INFINITI_DPU_RETIRE_GEN_MASK    ((1ULL << 30) - 1ULL)

static inline uint64_t infiniti_dpu_retire_pack(uint32_t gen, bool valid, bool has_fc, uint32_t frame)
{
    return ((((uint64_t)gen) & INFINITI_DPU_RETIRE_GEN_MASK) << INFINITI_DPU_RETIRE_GEN_SHIFT) |
           (valid ? INFINITI_DPU_RETIRE_VALID_BIT : 0ULL) |
           (has_fc ? INFINITI_DPU_RETIRE_HAS_FC_BIT : 0ULL) |
           (uint64_t)frame;
}

static inline bool infiniti_dpu_retire_is_valid(uint64_t st)
{
    return (st & INFINITI_DPU_RETIRE_VALID_BIT) != 0ULL;
}

static inline bool infiniti_dpu_retire_has_fc(uint64_t st)
{
    return (st & INFINITI_DPU_RETIRE_HAS_FC_BIT) != 0ULL;
}

static inline uint32_t infiniti_dpu_retire_frame(uint64_t st)
{
    return (uint32_t)(st & 0xFFFFFFFFULL);
}

static inline uint32_t infiniti_dpu_retire_gen(uint64_t st)
{
    return (uint32_t)((st >> INFINITI_DPU_RETIRE_GEN_SHIFT) & INFINITI_DPU_RETIRE_GEN_MASK);
}

static inline uint32_t infiniti_dpu_held_slot_mask(int shown_slot, int pending_slot, uint32_t boot_retiring_mask)
{
    uint32_t mask = boot_retiring_mask & ((1U << INFINITI_DPU_SLOT_COUNT) - 1U);
    if (shown_slot >= 0 && (uint32_t)shown_slot < INFINITI_DPU_SLOT_COUNT) {
        mask |= (1U << (unsigned)shown_slot);
    }
    if (pending_slot >= 0 && (uint32_t)pending_slot < INFINITI_DPU_SLOT_COUNT) {
        mask |= (1U << (unsigned)pending_slot);
    }
    return mask;
}

struct InfinitiDpuSlotKey {
    uint64_t first;
    uint64_t middle;
    uint64_t last;
    uint32_t iova;
    uint32_t pages;
    uint64_t mapping_serial;
};

struct InfinitiDpuSlotMeta {
    uint32_t seq;
    uint32_t reserved;
    struct InfinitiDpuSlotKey key;
};

static inline void infiniti_dpu_slot_meta_clear(struct InfinitiDpuSlotMeta *m)
{
    if (!m) return;
    __atomic_fetch_add(&m->seq, 1U, __ATOMIC_ACQ_REL);
    __atomic_store_n(&m->key.first, 0ULL, __ATOMIC_RELAXED);
    __atomic_store_n(&m->key.middle, 0ULL, __ATOMIC_RELAXED);
    __atomic_store_n(&m->key.last, 0ULL, __ATOMIC_RELAXED);
    __atomic_store_n(&m->key.iova, 0U, __ATOMIC_RELAXED);
    __atomic_store_n(&m->key.pages, 0U, __ATOMIC_RELAXED);
    __atomic_store_n(&m->key.mapping_serial, 0ULL, __ATOMIC_RELAXED);
    __atomic_fetch_add(&m->seq, 1U, __ATOMIC_RELEASE);
}

static inline void infiniti_dpu_slot_meta_publish(struct InfinitiDpuSlotMeta *m,
                                                  const uint64_t *pages, unsigned count,
                                                  uint32_t iova, uint64_t serial)
{
    if (!m || !pages || count == 0U || count > INFINITI_DPU_SLOT_PAGES || iova == 0U || serial == 0ULL) {
        infiniti_dpu_slot_meta_clear(m);
        return;
    }
    __atomic_fetch_add(&m->seq, 1U, __ATOMIC_ACQ_REL);
    __atomic_store_n(&m->key.first, pages[0] & 0x0000FFFFFFFFF000ULL, __ATOMIC_RELAXED);
    __atomic_store_n(&m->key.middle, pages[count / 2U] & 0x0000FFFFFFFFF000ULL, __ATOMIC_RELAXED);
    __atomic_store_n(&m->key.last, pages[count - 1U] & 0x0000FFFFFFFFF000ULL, __ATOMIC_RELAXED);
    __atomic_store_n(&m->key.iova, iova, __ATOMIC_RELAXED);
    __atomic_store_n(&m->key.pages, (uint32_t)count, __ATOMIC_RELAXED);
    __atomic_store_n(&m->key.mapping_serial, serial, __ATOMIC_RELAXED);
    __atomic_fetch_add(&m->seq, 1U, __ATOMIC_RELEASE);
}

static inline bool infiniti_dpu_slot_meta_snapshot(const struct InfinitiDpuSlotMeta *m,
                                                   struct InfinitiDpuSlotKey *out)
{
    if (!m || !out) return false;
    for (unsigned tries = 0U; tries < 64U; ++tries) {
        const uint32_t s0 = __atomic_load_n(&m->seq, __ATOMIC_ACQUIRE);
        if ((s0 & 1U) != 0U) {
            continue;
        }
        struct InfinitiDpuSlotKey tmp;
        tmp.first          = __atomic_load_n(&m->key.first, __ATOMIC_RELAXED);
        tmp.middle         = __atomic_load_n(&m->key.middle, __ATOMIC_RELAXED);
        tmp.last           = __atomic_load_n(&m->key.last, __ATOMIC_RELAXED);
        tmp.iova           = __atomic_load_n(&m->key.iova, __ATOMIC_RELAXED);
        tmp.pages          = __atomic_load_n(&m->key.pages, __ATOMIC_RELAXED);
        tmp.mapping_serial = __atomic_load_n(&m->key.mapping_serial, __ATOMIC_RELAXED);
        __atomic_thread_fence(__ATOMIC_ACQUIRE);
        const uint32_t s1 = __atomic_load_n(&m->seq, __ATOMIC_ACQUIRE);
        if (s0 == s1) {
            if (tmp.mapping_serial == 0ULL || tmp.first == 0ULL || tmp.iova == 0U || tmp.pages == 0U) {
                return false;
            }
            *out = tmp;
            return true;
        }
    }
    return false;
}

static inline bool infiniti_dpu_slot_is_scanout_busy(bool dpu_live,
                                                     const struct InfinitiDpuSlotKey *key,
                                                     uint64_t query_first_pa,
                                                     bool slot_held,
                                                     bool hw_iova_in_use)
{
    if (!dpu_live || !key || query_first_pa == 0ULL) {
        return false;
    }
    if (key->mapping_serial == 0ULL || key->iova == 0U || key->first != query_first_pa) {
        return false;
    }
    return slot_held || hw_iova_in_use;
}

// --- Command-Mode Hardware VBlank IRQ helpers (INTF_1_TEAR_INTR) ---

// Canoe SDE uses TOP_INTR2 bits 0..5 for CTL0..5 DONE. This is a
// passive sample of a potentially sticky bit. Neither high samples nor
// observed low-to-high transitions measure transmitted or distinct frames.
struct InfinitiDpuCtlProbe {
    uint64_t samples;
    uint64_t high;
    uint64_t rises;
    uint64_t invalid;
    uint32_t mask;
    uint32_t last_status;
    uint32_t last_frame;
    bool saw_low;
};

static inline uint32_t infiniti_dpu_ctl_probe_mask(bool observe, int ctl)
{
    return observe && ctl >= 0 && (uint32_t)ctl < INFINITI_DPU_CTL_COUNT
        ? 1U << (uint32_t)ctl : 0U;
}

static inline void infiniti_dpu_ctl_probe_sample(struct InfinitiDpuCtlProbe *s,
                                                  uint32_t status, uint32_t frame)
{
    if (!s || !s->mask || s->samples == UINT64_MAX) return;
    ++s->samples;
    s->last_status = status;
    s->last_frame = frame;
    if (status == 0xFFFFFFFFU) {
        ++s->invalid;
        s->saw_low = false;
    } else if (status & s->mask) {
        ++s->high;
        if (s->saw_low) ++s->rises;
        s->saw_low = false;
    } else {
        s->saw_low = true;
    }
}

enum InfinitiDpuVsyncAction {
    INFINITI_DPU_VSYNC_ACT_NONE     = 0,
    INFINITI_DPU_VSYNC_ACT_VBLANK   = 1,
    INFINITI_DPU_VSYNC_ACT_SPURIOUS = 2,
    INFINITI_DPU_VSYNC_ACT_STORM    = 3,
};

struct InfinitiDpuVsyncStats {
    uint64_t count;
    uint64_t last_abs;
    uint64_t last_cont;
    uint32_t last_frame;
    uint32_t last_rdptr;
    uint32_t dt_samples;
    uint32_t dt_last_us;
    uint32_t dt_min_us;
    uint32_t dt_max_us;
    uint32_t spurious_total;
    uint32_t spurious_streak;
    uint32_t storm_limit;
    uint32_t storm_tripped;
    uint32_t mode;
    uint32_t target_mask;
};

struct InfinitiDpuVsyncSnap {
    uint64_t count;
    uint64_t abs_time;
    uint64_t cont_time;
    uint32_t frame;
    uint32_t rdptr;
    uint32_t dt_last_us;
    uint32_t dt_min_us;
    uint32_t dt_max_us;
    uint32_t spurious;
    uint32_t storm_tripped;
    uint32_t mode;
};

static inline uint32_t infiniti_dpu_vsync_mode_mask(uint32_t mode)
{
    switch (mode) {
    case INFINITI_DPU_VSYNC_MODE_RD_PTR:    return INFINITI_DPU_TEAR_IRQ_RD_PTR;
    case INFINITI_DPU_VSYNC_MODE_AR_DONE:   return INFINITI_DPU_TEAR_IRQ_AR_DONE;
    case INFINITI_DPU_VSYNC_MODE_TE_ASSERT: return INFINITI_DPU_TEAR_IRQ_TE_ASSERT;
    case INFINITI_DPU_VSYNC_MODE_WR_PTR:    return INFINITI_DPU_TEAR_IRQ_WR_PTR;
    default:                                return 0U;
    }
}

static inline uint32_t infiniti_dpu_vsync_rdptr_cfg_sanitize(uint32_t cur_cfg, uint32_t tear_init,
                                                             uint32_t sync_height, uint32_t panel_height)
{
    const uint32_t cur  = cur_cfg & 0xFFFFU;
    const uint32_t init = tear_init & 0xFFFFU;
    const uint32_t sh   = sync_height & 0xFFFFU;
    const uint32_t min_line = (init > 0U && init < 0xFFFEU) ? (init + 1U) : 1U;
    uint32_t max_line = 0xFFF0U;
    if (sh >= min_line && sh < 0xFFFFU) {
        max_line = sh;
    } else if (panel_height >= min_line && panel_height < 0xFFFFU) {
        max_line = panel_height;
    }
    if (cur >= min_line && cur <= max_line) {
        return cur;
    }
    return min_line;
}

static inline uint32_t infiniti_dpu_ticks_to_us(uint64_t ticks, uint64_t ticks_per_sec)
{
    if (ticks == 0ULL || ticks_per_sec == 0ULL) {
        return 0U;
    }
    const uint64_t secs = ticks / ticks_per_sec;
    const uint64_t rem  = ticks % ticks_per_sec;
    if (secs >= 4294ULL) {
        return 0xFFFFFFFFU;
    }
    const uint64_t us = secs * 1000000ULL + (rem * 1000000ULL) / ticks_per_sec;
    return (us > 0xFFFFFFFFULL) ? 0xFFFFFFFFU : (uint32_t)us;
}

static inline void infiniti_dpu_vsync_stats_init(struct InfinitiDpuVsyncStats *s,
                                                 uint32_t mode, uint32_t storm_limit)
{
    if (!s) return;
    s->count           = 0ULL;
    s->last_abs        = 0ULL;
    s->last_cont       = 0ULL;
    s->last_frame      = 0U;
    s->last_rdptr      = 0U;
    s->dt_samples      = 0U;
    s->dt_last_us      = 0U;
    s->dt_min_us       = 0U;
    s->dt_max_us       = 0U;
    s->spurious_total  = 0U;
    s->spurious_streak = 0U;
    s->storm_limit     = storm_limit ? storm_limit : INFINITI_DPU_VSYNC_STORM_LIMIT;
    s->storm_tripped   = 0U;
    s->mode            = mode;
    s->target_mask     = infiniti_dpu_vsync_mode_mask(mode);
}

static inline void infiniti_dpu_vsync_stats_on_wake(struct InfinitiDpuVsyncStats *s)
{
    if (!s) return;
    s->last_abs        = 0ULL;
    s->spurious_streak = 0U;
}

static inline enum InfinitiDpuVsyncAction
infiniti_dpu_vsync_stats_step(struct InfinitiDpuVsyncStats *s, uint32_t tear_status,
                              uint64_t abs_now, uint64_t cont_now, uint64_t ticks_per_sec,
                              uint32_t frame, uint32_t rdptr)
{
    if (!s || s->target_mask == 0U || s->storm_tripped != 0U) {
        return INFINITI_DPU_VSYNC_ACT_NONE;
    }
    if ((tear_status & s->target_mask) != 0U) {
        s->spurious_streak = 0U;
        if (s->last_abs != 0ULL && abs_now > s->last_abs) {
            const uint32_t dt_us = infiniti_dpu_ticks_to_us(abs_now - s->last_abs, ticks_per_sec);
            s->dt_last_us = dt_us;
            if (s->dt_samples == 0U || dt_us < s->dt_min_us) {
                s->dt_min_us = dt_us;
            }
            if (dt_us > s->dt_max_us) {
                s->dt_max_us = dt_us;
            }
            s->dt_samples++;
        }
        s->last_abs   = abs_now;
        s->last_cont  = cont_now;
        s->last_frame = frame;
        s->last_rdptr = rdptr;
        s->count++;
        return INFINITI_DPU_VSYNC_ACT_VBLANK;
    }

    s->spurious_total++;
    s->spurious_streak++;
    if (s->spurious_streak >= s->storm_limit) {
        s->storm_tripped = 1U;
        return INFINITI_DPU_VSYNC_ACT_STORM;
    }
    return INFINITI_DPU_VSYNC_ACT_SPURIOUS;
}

static inline void infiniti_dpu_vsync_stats_to_snap(const struct InfinitiDpuVsyncStats *s,
                                                    struct InfinitiDpuVsyncSnap *out)
{
    if (!out) return;
    if (!s) {
        out->count         = 0ULL;
        out->abs_time      = 0ULL;
        out->cont_time     = 0ULL;
        out->frame         = 0U;
        out->rdptr         = 0U;
        out->dt_last_us    = 0U;
        out->dt_min_us     = 0U;
        out->dt_max_us     = 0U;
        out->spurious      = 0U;
        out->storm_tripped = 0U;
        out->mode          = INFINITI_DPU_VSYNC_MODE_OFF;
        return;
    }
    out->count         = s->count;
    out->abs_time      = s->last_abs;
    out->cont_time     = s->last_cont;
    out->frame         = s->last_frame;
    out->rdptr         = s->last_rdptr;
    out->dt_last_us    = s->dt_last_us;
    out->dt_min_us     = s->dt_min_us;
    out->dt_max_us     = s->dt_max_us;
    out->spurious      = s->spurious_total;
    out->storm_tripped = s->storm_tripped;
    out->mode          = s->mode;
}

// Resolve active command-mode DSI INTF and TEAR_INTR offsets from probed intf_idx/intf_off.
// INTF1 -> 0x18F000 / 0x18F800, INTF2 -> 0x190000 / 0x190800; falls back to INTF1 when < 0 or other.
static inline void infiniti_dpu_resolve_tear_intf(int intf_idx, uint32_t probed_intf_off,
                                                  uint32_t *intf_idx_out, uint32_t *intf_off_out,
                                                  uint32_t *tear_base_out, uint32_t *other_tear_base_out)
{
    uint32_t idx   = 1U;
    uint32_t ioff  = INFINITI_DPU_INTF1_BASE;
    uint32_t tear  = INFINITI_DPU_INTF1_TEAR_INTR_EN;
    uint32_t other = INFINITI_DPU_INTF2_TEAR_INTR_EN;
    if (intf_idx == 2) {
        const uint32_t intf2_base = INFINITI_DPU_INTF_BASE + 2U * INFINITI_DPU_INTF_STEP;
        idx   = 2U;
        ioff  = (probed_intf_off == intf2_base) ? probed_intf_off : intf2_base;
        tear  = INFINITI_DPU_INTF2_TEAR_INTR_EN;
        other = INFINITI_DPU_INTF1_TEAR_INTR_EN;
    } else if (intf_idx == 1) {
        idx   = 1U;
        ioff  = (probed_intf_off == INFINITI_DPU_INTF1_BASE) ? probed_intf_off : INFINITI_DPU_INTF1_BASE;
        tear  = INFINITI_DPU_INTF1_TEAR_INTR_EN;
        other = INFINITI_DPU_INTF2_TEAR_INTR_EN;
    }
    if (intf_idx_out)        *intf_idx_out        = idx;
    if (intf_off_out)        *intf_off_out        = ioff;
    if (tear_base_out)       *tear_base_out       = tear;
    if (other_tear_base_out) *other_tear_base_out = other;
}

static inline bool infiniti_dpu_mdss_intr_is_blocking(uint32_t mdss_st)
{
    return (mdss_st & INFINITI_DPU_MDSS_HW_INTR_BLOCKING) != 0U;
}

enum InfinitiDpuSleepOp {
    INFINITI_DPU_SLEEP_OP_NOOP  = 0,
    INFINITI_DPU_SLEEP_OP_SLEEP = 1,
    INFINITI_DPU_SLEEP_OP_WAKE  = 2,
};

static inline enum InfinitiDpuSleepOp
infiniti_dpu_vsync_sleep_transition(bool attached, bool enabled, bool storm_tripped,
                                    uint32_t target_mask, bool was_sleeping, bool want_sleeping,
                                    bool *next_sleeping_out)
{
    if (!attached) {
        if (next_sleeping_out) *next_sleeping_out = was_sleeping;
        return INFINITI_DPU_SLEEP_OP_NOOP;
    }
    if (want_sleeping) {
        if (next_sleeping_out) *next_sleeping_out = true;
        return was_sleeping ? INFINITI_DPU_SLEEP_OP_NOOP : INFINITI_DPU_SLEEP_OP_SLEEP;
    }
    if (next_sleeping_out) *next_sleeping_out = false;
    if (!was_sleeping) {
        return INFINITI_DPU_SLEEP_OP_NOOP;
    }
    if (enabled && !storm_tripped && target_mask != 0U) {
        return INFINITI_DPU_SLEEP_OP_WAKE;
    }
    return INFINITI_DPU_SLEEP_OP_NOOP;
}

// Command-mode TEAR_AUTOREF screen-off pause/resume helpers.
// Pausing INTF_TEAR_AUTOREF stops DPU13 120 Hz SSPP DDR DMA while panel GRAM holds
// the already-blanked black frame; video-mode or uninitialized/bus-error values are rejected.
static inline bool infiniti_dpu_autoref_should_pause(bool feature_enabled,
                                                     bool already_paused,
                                                     uint32_t timing_en,
                                                     uint32_t te_en,
                                                     uint32_t autoref_reg)
{
    if (!feature_enabled || already_paused) {
        return false;
    }
    if (timing_en != 0U) {
        return false;
    }
    if ((te_en & 1U) == 0U || te_en == 0xFFFFFFFFU) {
        return false;
    }
    if (autoref_reg == 0xFFFFFFFFU || (autoref_reg & INFINITI_DPU_TEAR_AUTOREF_EN) == 0U) {
        return false;
    }
    return true;
}

// sde_hw_intf_setup_autorefresh_config clears only the enable bit. Keep
// the configured period intact while the command-mode interface sleeps.
static inline uint32_t infiniti_dpu_autoref_pause_value(uint32_t current)
{
    return current & ~INFINITI_DPU_TEAR_AUTOREF_EN;
}

// A reset counter is not a forward interval. Refuse unreadable samples and
// allow the 32-bit INTF frame counter to wrap during a bounded wait.
static inline bool infiniti_dpu_frames_advanced(uint32_t start, uint32_t now, uint32_t count)
{
    const uint32_t delta = now - start;
    return start != 0xFFFFFFFFU && now != 0xFFFFFFFFU && count != 0U &&
           delta >= count && delta < 0x80000000U;
}

// Mirrors _sde_encoder_phys_cmd_is_ongoing_pptx. Unreadable WR_PTR data
// cannot certify an idle command path.
static inline bool infiniti_dpu_transfer_idle(uint32_t line, uint32_t height)
{
    return height != 0U && line != 0xFFFFFFFFU && (line == 0U || line >= height);
}

static inline uint32_t infiniti_dpu_autoref_restore_value(uint32_t saved_reg)
{
    if (saved_reg != 0U && saved_reg != 0xFFFFFFFFU &&
        (saved_reg & INFINITI_DPU_TEAR_AUTOREF_EN) != 0U) {
        return saved_reg;
    }
    return INFINITI_DPU_TEAR_AUTOREF_DEFAULT;
}

// Effective display sleep state combines IOMobileFramebufferLegacy's powered
// state (+0x1c10, driven by request_power_change) with IOKit PM state.
static inline bool infiniti_display_should_sleep(bool legacy_powered, bool pm_awake)
{
    return !legacy_powered || !pm_awake;
}

// Command-mode wake recovery: if restoring INTF_TEAR_AUTOREF + CTL_FLUSH did not
// self-latch within the TE window when need_ctl_start was false, issue one CTL_START
// kickoff to restart the paused auto-refresh train.
static inline bool infiniti_dpu_autoref_need_wake_kick(bool trigger_flush,
                                                       bool live,
                                                       uint32_t flush_mask,
                                                       bool need_ctl_start,
                                                       bool flushed_after_write)
{
    return trigger_flush && live && flush_mask != 0U && !need_ctl_start && !flushed_after_write;
}

#define INFINITI_DPU_WAIT_SPIN_CAP_US   200U
#define INFINITI_DPU_WAIT_SPIN_STEP_US  20U
#define INFINITI_DPU_WAIT_SLEEP_STEP_US 200U

static inline uint32_t infiniti_dpu_wait_next_step_us(uint32_t elapsed_us,
                                                      uint32_t budget_us,
                                                      bool *should_sleep_out)
{
    if (should_sleep_out) {
        *should_sleep_out = false;
    }
    if (elapsed_us >= budget_us) {
        return 0U;
    }
    const uint32_t rem = budget_us - elapsed_us;
    if (elapsed_us < INFINITI_DPU_WAIT_SPIN_CAP_US) {
        const uint32_t spin_rem = INFINITI_DPU_WAIT_SPIN_CAP_US - elapsed_us;
        uint32_t step = INFINITI_DPU_WAIT_SPIN_STEP_US;
        if (step > spin_rem) step = spin_rem;
        if (step > rem) step = rem;
        return step;
    }
    if (should_sleep_out) {
        *should_sleep_out = true;
    }
    return (rem < INFINITI_DPU_WAIT_SLEEP_STEP_US) ? rem : INFINITI_DPU_WAIT_SLEEP_STEP_US;
}

static inline uint64_t infiniti_dpu_latch_confirm_abs(uint64_t hw_vsync_abs,
                                                      uint64_t latch_start,
                                                      uint64_t latch_now)
{
    if (hw_vsync_abs != 0ULL && hw_vsync_abs >= latch_start && hw_vsync_abs <= latch_now) {
        return hw_vsync_abs;
    }
    return latch_now;
}

static inline void infiniti_dpu_timer_note_fired(volatile uint32_t *fired_gen, uint32_t gen)
{
    if (!fired_gen) return;
    uint32_t cur = __atomic_load_n(fired_gen, __ATOMIC_RELAXED);
    while ((int32_t)(gen - cur) > 0 &&
           !__atomic_compare_exchange_n(fired_gen, &cur, gen, false, __ATOMIC_RELEASE, __ATOMIC_RELAXED)) {
    }
}

static inline bool infiniti_dpu_timer_should_dispatch(bool armed, uint32_t armed_gen, uint32_t fired_gen)
{
    return armed && (fired_gen == armed_gen);
}

// --- Kernel runtime entry points (implemented in InfinitiDpuDirect.cpp) ---
#if !defined(INFINITI_DPU_SKIP_UFS_DECLS)
extern volatile uint32_t native_ufs_dpu_state;
uint32_t native_ufs_dpu_map(unsigned slot, const uint64_t *pages, unsigned count);
#endif

bool     infiniti_dpu_direct_start(uint64_t panel_pa, uint32_t width, uint32_t height, uint32_t stride, uint32_t mode);
void     infiniti_dpu_direct_stop(void);
bool     infiniti_dpu_flip(uint32_t iova, uint32_t stride);
bool     infiniti_dpu_flip_ubwc(uint32_t slot_iova, const struct InfinitiDpuUbwcParams *ubwc);
void     infiniti_dpu_note_scanout_anchor(uint64_t anchor_pa, bool add);
bool     infiniti_dpu_lookup_ubwc_companion(uint64_t anchor_pa, void **companion_desc_out,
                                            struct InfinitiDpuUbwcParams *params_out);
bool     native_adreno_dpu_ubwc_ready(void);
bool     infiniti_dpu_claim_ubwc_frame(uint64_t anchor_pa, void *companion_desc,
                                     uint32_t epoch, uint32_t producer);
bool     infiniti_dpu_ubwc_matches_claimed(uint64_t anchor_pa, void *companion_desc,
                                           uint32_t epoch, uint32_t producer);
bool     infiniti_dpu_ubwc_present_failed(void);
bool     infiniti_dpu_flush_pending(uint32_t *raw_flush);
bool            infiniti_dpu_iova_in_use(uint32_t iova);
bool            infiniti_dpu_iova_in_use_for_latch(uint32_t iova);
const uint64_t *infiniti_dpu_slot_l3_leaves(uint32_t iova);
void            infiniti_dpu_slot_unmap(unsigned slot);
void            infiniti_dpu_note_slots(int shown_slot, int pending_slot, uint32_t boot_retiring_mask);
bool            infiniti_dpu_poll_retiring_slots(void);
bool            infiniti_dpu_faulted(void);
uint32_t infiniti_dpu_active_addr(void);
uint32_t infiniti_dpu_panel_iova(void);
uint32_t infiniti_dpu_panel_stride(void);

int      infiniti_dpu_vsync_irq_start(void (*cb)(void *), void *ctx, uint32_t mode);
void     infiniti_dpu_vsync_irq_stop(void);
void     infiniti_dpu_vsync_irq_set_sleep(bool sleeping);
bool     native_infiniti_display_is_sleeping(void);
bool     infiniti_dpu_vsync_irq_active(void);
bool     infiniti_dpu_vsync_irq_snapshot(struct InfinitiDpuVsyncSnap *out);
uint32_t infiniti_dpu_vsync_irq_count32(void);
void     infiniti_dpu_log_diag(void);

#ifdef __cplusplus
}
#endif
