// SPDX-License-Identifier: BSD-2-Clause-Patent
// Compile the test and the host driver with XMETAL_TEST_FRAGMENT_PREFETCH=1.
#include "../NativePrograms.hpp"
#include "TimelineChannel.hpp"
#import "../xMetalRender.h"
#import "../System/LibraryFiles.h"
using namespace xmetal::driver;
using namespace xmetal::driver::test;
namespace air=xmetal::air;
@interface xMetalDevice (PrefetchTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalLibrary (PrefetchTest)
- (const air::Library *)catalog;
@end
dispatch_queue_t fragmentQueue(unsigned lane);

static xMetalFunction *function(xMetalLibrary *lib,bool perspective)
{
    NSString *name=@"fixed_frag_lph_cph";
    auto values=[MTLFunctionConstantValues new];
    for (MTLFunctionConstant *c in [lib newFunctionWithName:name].functionConstantsDictionary.allValues) {
        uint32_t value=0;
        switch (c.index) {
        case 5: case 7: case 15: case 32: case 51: case 53: value=1; break;
        case 28: value=0x44; break;
        case 29: value=63; break;
        case 46: value=perspective; break;
        }
        [values setConstantValue:&value type:c.type withName:c.name];
    }
    NSError *error=nil;
    auto f=[lib newFunctionWithName:name constantValues:values error:&error];
    CHECK(f && !error && f.variant);
    return f;
}

int main(int argc,char **argv)
{
    if (argc!=4) return 2;
    bool warm=!strcmp(argv[3],"warm");
    @autoreleasepool {
        auto channel=std::make_unique<TimelineChannel>();
        channel->host.device.va_size=128u<<20;
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto d=[[xMetalDevice alloc] initWithSession:session];
        NSError *error=nil;
        auto lib=[d newLibraryWithFile:@(argv[1]) error:&error];
        CHECK(lib && !error && const_cast<air::Library *>(lib.catalog)->enableGraphicsCache(argv[2],{}));
        auto drain=[] {
            for (unsigned lane=0; lane<2; ++lane)
                dispatch_sync(fragmentQueue(lane), ^{});
        };
        // No second variant is needed to start the first compile. A second
        // instance of the same function must not consume another ticket.
        auto a=function(lib,false), b=function(lib,false);
        CHECK(a.variant==b.variant && FragmentPrefetch::outstanding()==1);
        drain();
        auto &direct=a.variant->programs;
        NativeBuildTiming timing;
        auto used=direct.getDirectGraphics(air::Stage::Fragment,"fixed_frag_lph_cph",[](ProgramSet &){return false;},false,&timing);
        CHECK(used && !timing.ran && timing.prefetchClaimed && timing.prefetchReady && used->controlsAnalyzed);
        CHECK(!FragmentPrefetch::outstanding());
        // Prevent both workers making progress so an immediate pipeline
        // request deterministically wins. The delayed job must not rebuild.
        for (unsigned lane=0; lane<2; ++lane) dispatch_suspend(fragmentQueue(lane));
        auto c=function(lib,true);
        CHECK(a.variant!=c.variant && FragmentPrefetch::outstanding()==1);
        auto &later=c.variant->programs;
        std::string err;
        auto first=later.getDirectGraphics(air::Stage::Fragment,"fixed_frag_lph_cph",[&](ProgramSet &set) {
            set.primary=lib.catalog->compileBaseFragment(d.chipID,"fixed_frag_lph_cph",c.variant->bindings,
                set.controls,set.controlsAnalyzed,err,false);
            return bool(set.primary);
        },false,&timing);
        CHECK(first && timing.ran && timing.prefetchClaimed && !timing.prefetchReady);
        CHECK(!FragmentPrefetch::outstanding());
        for (unsigned lane=0; lane<2; ++lane) dispatch_resume(fragmentQueue(lane));
        drain();
        CHECK(FragmentPrefetch::outstanding()==0 && lib.catalog->graphicsCacheHits()==(warm?2:0));
        CHECK(!later.getDirectGraphics(air::Stage::Fragment,"fixed_frag_lph_cph",[](ProgramSet &){return false;},true));
        // A delayed prefetch of a key already claimed by the foreground
        // must not block a different key on the same serial worker lane.
        NativePrograms claimed, next;
        const std::string symbol="fixed_frag_lph_cph";
        bool enqueue=false;
        auto stale=claimed.scheduleFragment(symbol,enqueue);
        CHECK(stale && enqueue);
        auto other=next.scheduleFragment(symbol,enqueue);
        CHECK(other && enqueue);
        auto *claimedBank=&claimed, *nextBank=&next;
        auto advanced=dispatch_semaphore_create(0);
        auto got=claimed.getDirectGraphics(air::Stage::Fragment,symbol,[&](ProgramSet &built) {
            auto start=NativeBuildTiming::Clock::now();
            auto lane=fragmentQueue(0);
            dispatch_async(lane, ^{
                CHECK(!claimedBank->prefetchFragment(symbol,*stale,[](ProgramSet &) {
                    CHECK(false);
                    return false;
                }));
            });
            dispatch_async(lane, ^{
                @autoreleasepool {
                    auto program=nextBank->prefetchFragment(symbol,*other,[&](ProgramSet &set) {
                        std::string detail;
                        set.primary=lib.catalog->compileBaseFragment(d.chipID,symbol,c.variant->bindings,
                            set.controls,set.controlsAnalyzed,detail,false);
                        return bool(set.primary);
                    });
                    CHECK(program && program->controlsAnalyzed);
                    dispatch_semaphore_signal(advanced);
                }
            });
            auto status=dispatch_semaphore_wait(advanced,dispatch_time(DISPATCH_TIME_NOW,2*NSEC_PER_SEC));
            auto elapsed=std::chrono::duration_cast<NativeBuildTiming::Micros>(NativeBuildTiming::Clock::now()-start);
            std::fprintf(stderr,"same-lane independent restore us=%lld advanced=%d\n",
                         static_cast<long long>(elapsed.count()),int(!status));
            CHECK(!status);
            built.primary=lib.catalog->compileBaseFragment(d.chipID,symbol,a.variant->bindings,
                built.controls,built.controlsAnalyzed,err,false);
            return bool(built.primary);
        },false,&timing);
        CHECK(got && timing.ran && timing.prefetchClaimed && !timing.prefetchReady);
        drain();
        auto otherHit=next.getDirectGraphics(air::Stage::Fragment,symbol,
            [](ProgramSet &) { CHECK(false); return false; },false,&timing);
        CHECK(otherHit && timing.prefetchReady && timing.prefetchClaimed && !timing.ran);
        CHECK(!FragmentPrefetch::outstanding());
        CHECK(lib.catalog->graphicsCacheHits()==(warm?4:2));
        std::vector<std::shared_ptr<FragmentPrefetch>> tickets;
        NativePrograms bank;
        for (unsigned i=0;i<FragmentPrefetch::limit;++i) {
            bool queued=false;
            auto item=bank.scheduleFragment(std::to_string(i),queued);
            CHECK(item && queued);
            tickets.push_back(item);
        }
        bool queued=true;
        CHECK(!bank.scheduleFragment("full",queued) && !queued);
        tickets.clear();
        auto failed=bank.scheduleFragment("retry",queued);
        CHECK(failed && queued && !bank.prefetchFragment("retry",*failed,[](ProgramSet &){return false;}));
        CHECK(!bank.getDirectGraphics(air::Stage::Fragment,"retry",[](ProgramSet &){return false;},false,&timing));
        CHECK(timing.ran && timing.prefetchClaimed && !timing.prefetchReady && !FragmentPrefetch::outstanding());
        printf("PASS fragment prefetch single key, canonical alias, foreground claim, ready, point isolation, 32-ticket cap and retry; %s hits %llu\n",
              argv[3],lib.catalog->graphicsCacheHits());
    }
}
