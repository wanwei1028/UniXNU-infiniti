// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import "xMetalLibrary.h"
#include "xMetalAir.hpp"

// Only pass a validated, exclusively owned catalog. Its internal data may
// outlive the file descriptor and the input dispatch data.
@interface xMetalLibrary (Storage)
#if defined(XMETAL_DRIVER_BUNDLE)
- (void)attachCompilerReflection:(id<MTLLibrary>)source;
#endif
- (instancetype)initWithDevice:(xMetalDevice *)device snapshot:(std::vector<uint8_t>)bytes
                         error:(NSError **)error;
- (instancetype)initWithDevice:(xMetalDevice *)device
                       catalog:(std::unique_ptr<xmetal::air::Library>)catalog
                         error:(NSError **)error;
@end
