// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import "../xMetalLibrary.h"

static inline bool xMetalReflectable(MTLPipelineOption options)
{
    return !(options&~(MTLPipelineOptionBindingInfo|MTLPipelineOptionBufferTypeInfo));
}

static inline bool xMetalCanCompile(MTLPipelineOption options, NSArray<id<MTLBinaryArchive>> *archives=nil,
                                    NSError **error=nullptr)
{
    const bool supported=xMetalReflectable(MTLPipelineOption(options & ~MTLPipelineOptionFailOnBinaryArchiveMiss));
    if (supported && (!(options & MTLPipelineOptionFailOnBinaryArchiveMiss) || !archives.count)) return true;
    if (error) *error=[NSError errorWithDomain:MTLLibraryErrorDomain
        code:supported ? MTLLibraryErrorCompileFailure : MTLLibraryErrorUnsupported
        userInfo:@{NSLocalizedDescriptionKey:supported ? @"No compatible binary pipeline in the supplied archives" :
                                                           @"Unsupported pipeline compiler options"}];
    return false;
}

MTLComputePipelineReflection *xMetalComputeReflection(xMetalFunction *,MTLPipelineOption,NSError **);
MTLRenderPipelineReflection *xMetalRenderReflection(xMetalFunction *vertex,xMetalFunction *fragment,
    xMetalFunction *tile,xMetalFunction *object,xMetalFunction *mesh,MTLPipelineOption,NSError **);
MTLFunctionReflection *xMetalFunctionInfo(xMetalFunction *);
