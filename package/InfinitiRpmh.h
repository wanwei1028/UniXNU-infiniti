/* SPDX-License-Identifier: BSD-2-Clause-Patent */
/* Shared SM8850 (PLK110 / OnePlus 15) CMD-DB (0x81C60000) & APPS RSC DRV2 (0x18920000)
 * RPMh active TCS 0..2 synchronization and command submission layer. */
#ifndef INFINITI_RPMH_H
#define INFINITI_RPMH_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    uint32_t addr;
    uint32_t data;
} InfinitiRpmhCmd;

/* Global lock serializing APPS RSC DRV2 (0x18920000) active TCS 0..2 accesses
 * across ADSP, USB, Touch, Wi-Fi, MPSS, and IPA.
 * NOTE: native_infiniti_rpmh_send_* and native_infiniti_rpmh_vrm_* acquire this
 * lock internally; callers must not hold it when invoking those helpers. */
void native_infiniti_rpmh_lock(void);
void native_infiniti_rpmh_unlock(void);

/* Look up a resource address by name (1..8 ASCII bytes) in SM8850 CMD-DB (0x81C60000).
 * Safe to call with or without native_infiniti_rpmh_lock() held.
 * Returns the 32-bit RPMh resource address, or 0 if absent/invalid. */
uint32_t native_infiniti_rpmh_cmd_db_lookup(const char *name);

/* Submit 1..16 commands in a single active TCS transaction on APPS RSC DRV2.
 * Returns 0 on success, or negative errno (-EINVAL, -ENODEV, -EBUSY, -ETIMEDOUT, -EIO). */
int native_infiniti_rpmh_send_one(uint32_t addr, uint32_t data);
int native_infiniti_rpmh_send_batch(const InfinitiRpmhCmd *cmds, uint32_t count);
int native_infiniti_rpmh_send_batch_wait(const InfinitiRpmhCmd *cmds, uint32_t count, uint32_t wait_mask);

/* VRM regulator helpers (CMD-DB slave type 4):
 *   +0x00 voltage (mV), +0x04 enable (0/1), +0x08 mode.
 * native_infiniti_rpmh_vrm_set writes nonzero mv/mode and enable state in one TCS batch.
 * native_infiniti_rpmh_vrm_enable writes enable state (+0x04) only.
 * Returns 0 on success, or negative errno (-EINVAL, -ENOENT, -ENODEV, -EBUSY, -ETIMEDOUT, -EIO). */
int native_infiniti_rpmh_vrm_set(const char *name, uint32_t mv, uint32_t mode, bool enable);
int native_infiniti_rpmh_vrm_enable(const char *name, bool enable);

#ifdef __cplusplus
}
#endif

#endif /* INFINITI_RPMH_H */
