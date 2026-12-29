// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <stdio.h>
#ifdef XMETAL_APPLE_REFERENCE
#import <Metal/Metal.h>
int runFrameLoop(id<MTLDevice>, id<MTLLibrary>, FILE *);
#else
@class xMetalDevice, xMetalLibrary;
int runFrameLoop(xMetalDevice *, xMetalLibrary *, FILE *);
#endif
