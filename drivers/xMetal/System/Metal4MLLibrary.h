// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import "LibraryFiles.h"
#include "Metal4MLProgram.hpp"
#include <memory>

@interface xMetal4MLLibrary : NSObject <MTLLibrary> {
@public
    std::shared_ptr<const xmetal::ml::Program> _program;
}
- (instancetype)initWithDevice:(xMetalDevice *)device package:(NSURL *)url error:(NSError **)error;
@end
