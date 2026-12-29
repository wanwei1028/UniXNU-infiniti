// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "Sm8850Scm.h"

#if defined(KERNEL)
extern "C" {
void infiniti_platform_scm_lock(void) __attribute__((weak_import));
void infiniti_platform_scm_unlock(void) __attribute__((weak_import));
bool infiniti_platform_shm_bridge_enabled(void) __attribute__((weak_import));
void infiniti_platform_shm_bridge_set_enabled(void) __attribute__((weak_import));
bool infiniti_platform_scm_waitq_wait(uint32_t wq_ctx) __attribute__((weak_import));
void infiniti_platform_scm_waitq_wake(uint32_t wq_ctx, uint32_t flags) __attribute__((weak_import));
}

extern "C" const sm8850gpu::ScmPlatformHooks *sm8850_platform_scm_hooks()
{
    static const sm8850gpu::ScmPlatformHooks hooks{
        infiniti_platform_scm_lock,
        infiniti_platform_scm_unlock,
        infiniti_platform_shm_bridge_enabled,
        infiniti_platform_shm_bridge_set_enabled,
        infiniti_platform_scm_waitq_wait,
        infiniti_platform_scm_waitq_wake,
    };
    return &hooks;
}
#endif
