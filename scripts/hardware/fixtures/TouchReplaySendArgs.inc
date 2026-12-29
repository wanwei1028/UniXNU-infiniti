// SPDX-License-Identifier: BSD-2-Clause-Patent
// Board HID report logic used by the synthetic contact replay.
    struct SendArgs {
        const void *bytes;
        unsigned size;
        uint64_t timestamp;
    };
