// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

@class xMetalDevice;
bool xMetalValidArchives(xMetalDevice *device, NSArray<id<MTLBinaryArchive>> *archives);

inline NSOperationQueue *xMetalCompilationQueue()
{
    static NSOperationQueue *queue=[] {
        auto q=[NSOperationQueue new];
        q.name=@"org.unixnu.xmetal.compile";
        q.qualityOfService=NSQualityOfServiceUserInitiated;
        q.maxConcurrentOperationCount=MAX(1,NSProcessInfo.processInfo.activeProcessorCount);
        return q;
    }();
    return queue;
}

inline void xMetalCompileAsync(dispatch_block_t (^work)(void))
{
    [xMetalCompilationQueue() addOperationWithBlock:^{
        @autoreleasepool {
            dispatch_block_t completion=work();
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),completion);
        }
    }];
}
