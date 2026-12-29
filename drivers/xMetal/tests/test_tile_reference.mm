// SPDX-License-Identifier: BSD-2-Clause-Patent
// Public macOS Metal reference, with self-authored tile functions only.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <cstdio>
#include <cstdlib>
#include <vector>

#define CHECK(x) do { if (!(x)) { std::fprintf(stderr,"%s:%d: %s\n",__FILE__,__LINE__,#x); std::abort(); } } while (0)

unsigned checkTile(id<MTLDevice>, id<MTLCommandQueue>, id<MTLLibrary>, MTLPixelFormat,
                   unsigned, unsigned, unsigned, unsigned, uint16_t, FILE *);
NSDictionary *checkSystemTiles(id<MTLDevice>, NSString *);
int main(int argc,char **argv)
{
    if (argc!=2) return 2;
    @autoreleasepool {
        auto d=MTLCreateSystemDefaultDevice();
        CHECK(d);
        auto q=[d newCommandQueue];
        NSError *error=nil;
        auto lib=[d newLibraryWithURL:[NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[1]]] error:&error];
        CHECK(lib && !error);
        auto result=checkSystemTiles(d,[NSString stringWithUTF8String:argv[1]]);
        CHECK([result[@"verified"] boolValue] && [result[@"checkedBytes"] unsignedIntValue]==899200 &&
              [result[@"elapsedNs"] unsignedLongLongValue]>0);
        unsigned bytes=0,cases=0;
        for (auto format:{MTLPixelFormatRGBA8Unorm,MTLPixelFormatBGRA8Unorm})
            for (auto scale:{1u,2u}) for (auto w:{16u,48u}) for (auto h:{16u,32u})
                for (auto offset:{0u,3u}) for (auto gain:{0x3800u,0x3c00u}) @autoreleasepool {
                    auto n=checkTile(d,q,lib,format,scale,w,h,offset,uint16_t(gain),nullptr);
                    CHECK(n);
                    bytes+=n;
                    ++cases;
                }
        std::printf("PASS %s %u 16x16 tile render cases, %u exact bytes including offsets and source preservation\n",
                    d.name.UTF8String,cases,bytes);
    }
}
