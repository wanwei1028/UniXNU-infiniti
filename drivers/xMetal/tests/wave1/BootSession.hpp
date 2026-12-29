// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import <Foundation/Foundation.h>
#include <sys/sysctl.h>

static inline NSString *bootSession()
{
    char id[64]{};
    size_t length = sizeof(id);
    if (!sysctlbyname("kern.bootsessionuuid", id, &length, nullptr, 0) && length && length < sizeof(id))
        return [NSString stringWithUTF8String:id];
    struct timeval boot{};
    length = sizeof(boot);
    if (sysctlbyname("kern.boottime", &boot, &length, nullptr, 0)) return @"";
    return [NSString stringWithFormat:@"%lld.%06d", (long long)boot.tv_sec, boot.tv_usec];
}
