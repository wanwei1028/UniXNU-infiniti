// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import "../xMetalResourceID.h"
#import <objc/runtime.h>
#include "../NativeSampler.hpp"
#include "HostChannel.hpp"
#include <limits>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
using namespace sm8850gpu::draw;

@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface WrongSamplerObject : NSObject <NSCopying>
@end
@implementation WrongSamplerObject
- (id)copyWithZone:(NSZone *)zone { (void)zone; std::abort(); }
- (xMetalDevice *)device { std::abort(); }
@end

namespace {
xMetalDevice *open(Events &events)
{
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::make_unique<HostChannel>(events),session));
    return [[xMetalDevice alloc] initWithSession:std::move(session)];
}

void invalid(xMetalDevice *device, xMetalSamplerState *state, NSUInteger index)
{
    FragmentSampler s;
    s.normalized=true;
    s.index=0;
    s.minFilter=SampleFilter::Linear;
    CHECK(!fragmentSampler(device,state,index,s));
    CHECK(s.index==UINT32_MAX && !s.normalized && s.minFilter==SampleFilter::Invalid);
}

void matrix(xMetalDevice *device)
{
    const MTLSamplerAddressMode modes[]={MTLSamplerAddressModeClampToEdge, MTLSamplerAddressModeRepeat,
                                         MTLSamplerAddressModeMirrorRepeat};
    const SampleWrap wraps[]={SampleWrap::ClampToEdge,SampleWrap::Repeat,SampleWrap::MirrorRepeat};
    const uint32_t code[]={1,0,2};
    unsigned cases=0;
    for (unsigned x=0;x<3;++x) for (unsigned y=0;y<3;++y) for (unsigned z=0;z<3;++z)
    for (unsigned mode=0;mode<4;++mode) @autoreleasepool {
        auto d=[MTLSamplerDescriptor new];
        d.minFilter=(mode&1)?MTLSamplerMinMagFilterLinear:MTLSamplerMinMagFilterNearest;
        d.magFilter=(mode&2)?MTLSamplerMinMagFilterLinear:MTLSamplerMinMagFilterNearest;
        d.sAddressMode=modes[x];
        d.tAddressMode=modes[y];
        d.rAddressMode=modes[z];
        auto label=[NSMutableString stringWithString:@"immutable"];
        d.label=label;
        auto state=[device newSamplerStateWithDescriptor:d];
        [label appendString:@" copy"];
        d.label=@"changed";
        d.sAddressMode=MTLSamplerAddressModeClampToZero;
        d.minFilter=MTLSamplerMinMagFilterLinear;
        d.magFilter=MTLSamplerMinMagFilterNearest;
        CHECK(state.device==device && [state.label isEqualToString:@"immutable"]);
        for (NSUInteger index=0;index<16;++index) {
            FragmentSampler s;
            CHECK(fragmentSampler(device,state,index,s));
            CHECK(s.index==index && s.normalized && s.mip==SampleMip::None && !s.compare &&
                  !s.argumentBuffer && s.weightedAverage && s.maxAnisotropy==1 &&
                  s.lodMin==0 && s.lodMax==std::numeric_limits<float>::max() && s.lodBias==0);
            CHECK(s.s==wraps[x] && s.t==wraps[y] && s.r==wraps[z]);
            CHECK(s.minFilter==((mode&1)?SampleFilter::Linear:SampleFilter::Nearest));
            CHECK(s.magFilter==((mode&2)?SampleFilter::Linear:SampleFilter::Nearest));
            uint32_t words[4]={~0u,~0u,~0u,~0u};
            CHECK(sm8850gpu::draw::detail::sampledSampler(s,words));
            CHECK(words[0]==(2u+((mode&2)?4u:0u)+((mode&1)?16u:0u)+
                             (code[x]<<6)+(code[y]<<9)+(code[z]<<12)));
            CHECK(words[1]==(64u+(mode==3?(1u<<29):0u)) && !words[2] && !words[3]);
            ++cases;
        }
    }
    CHECK(cases==108*16);
    for (auto mip : {MTLSamplerMipFilterNearest,MTLSamplerMipFilterLinear})
    for (unsigned a = 0; a <= 4; ++a) {
        auto q = [MTLSamplerDescriptor new];
        q.sAddressMode = MTLSamplerAddressModeClampToZero;
        q.minFilter = q.magFilter = MTLSamplerMinMagFilterLinear;
        q.mipFilter = mip;
        q.maxAnisotropy = 1u << a;
        auto state = [device newSamplerStateWithDescriptor:q];
        FragmentSampler s{};
        CHECK(state && fragmentSampler(device,state,1,s));
        uint32_t words[4];
        CHECK(!sm8850gpu::draw::detail::sampledSampler(s,words,0));
        CHECK(!sm8850gpu::draw::detail::sampledSampler(s,words,16));
        for (unsigned n = 1; n <= 15; ++n) {
            CHECK(sm8850gpu::draw::detail::sampledSampler(s,words,n));
            CHECK(words[0] == ((a << 29) | (1u << 12) | (1u << 9) | (3u << 6) |
                               (a ? 40u : 20u) | unsigned(mip == MTLSamplerMipFilterLinear)));
            CHECK(words[1] == ((1u << 29) | ((n - 1) << 8)) && words[2] == 1 && !words[3]);
        }
    }
    for (unsigned mode=0; mode<4; ++mode) {
        auto q=[MTLSamplerDescriptor new];
        q.sAddressMode=q.tAddressMode=q.rAddressMode=MTLSamplerAddressModeRepeat;
        q.minFilter=(mode&1) ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
        q.magFilter=(mode&2) ? MTLSamplerMinMagFilterLinear : MTLSamplerMinMagFilterNearest;
        q.mipFilter=MTLSamplerMipFilterNearest;
        q.maxAnisotropy=4;
        auto state=[device newSamplerStateWithDescriptor:q];
        FragmentSampler bound{};
        CHECK(state && fragmentSampler(device,state,0,bound));
        CHECK(bound.maxAnisotropy==4 && bound.mip==SampleMip::Nearest);
        for (unsigned levels : {1u,4u,15u}) {
            uint32_t words[4];
            CHECK(sm8850gpu::draw::detail::sampledSampler(bound,words,levels));
            CHECK(words[0]==(0x40000000u | ((mode&1) ? 32u : 0u) | ((mode&2) ? 8u : 0u)));
            CHECK(words[1]==(((levels-1)<<8) | (mode==3 ? (1u<<29) : 0u)));
            CHECK(!words[2] && !words[3]);
        }
    }
    auto lod=[MTLSamplerDescriptor new];
    lod.mipFilter=MTLSamplerMipFilterNearest;
    lod.lodMinClamp=0.25f;
    lod.lodMaxClamp=2.5f;
    lod.lodBias=-0.75f;
    auto state=[device newSamplerStateWithDescriptor:lod];
    FragmentSampler s{};
    CHECK(state && fragmentSampler(device,state,3,s));
    uint32_t words[4];
    for (unsigned n=1; n<=15; ++n) {
        CHECK(sm8850gpu::draw::detail::sampledSampler(s,words,n));
        CHECK((words[0]&0x1fff0000)==0x1f400000);
        CHECK(words[1]==((n>1 ? 64u<<12 : 0u) | std::min(640u,(n-1)*256)));
    }
    std::puts("PASS 165 mip filter, anisotropy, transparent black, bias and LOD checks");
    std::printf("PASS 108 immutable xMetal sampler states, %u slot and descriptor checks\n",cases);
}

void renderBox(xMetalDevice *device)
{
    constexpr struct {
        bool normalized;
        unsigned filter;
        MTLSamplerMipFilter mip;
        uint32_t word0, word1;
    } cases[] = {
        {true,  0, MTLSamplerMipFilterNotMipmapped, 0x1242, 0x40},
        {true,  1, MTLSamplerMipFilterNotMipmapped, 0x1256, 0x20000040},
        {true,  1, MTLSamplerMipFilterLinear,       0x1255, 0x20000300},
        {true,  2, MTLSamplerMipFilterNotMipmapped, 0x127e, 0x40},
        {false, 1, MTLSamplerMipFilterNotMipmapped, 0x1256, 0x80000000},
    };
    auto d = [MTLSamplerDescriptor new];
    for (auto c : cases) for (bool average : {true, false}) {
        d.normalizedCoordinates = c.normalized;
        d.minFilter = d.magFilter = MTLSamplerMinMagFilter(c.filter);
        d.mipFilter = c.mip;
        d.lodAverage = average;
        auto state = [device newSamplerStateWithDescriptor:d];
        FragmentSampler s;
        CHECK(state && fragmentSampler(device,state,0,s));
        uint32_t words[4]{};
        CHECK(sm8850gpu::draw::detail::sampledSampler(s,words,c.mip ? 4 : 1));
        CHECK(words[0]==c.word0 && words[1]==c.word1 && !words[2] && !words[3]);
    }
    std::puts("PASS RenderBox 5 sampler descriptors, lodAverage on/off, A840 native words");
}

void negative(xMetalDevice *device,xMetalDevice *peer)
{
    CHECK(device!=peer && device.registryID==peer.registryID);
    auto d=[MTLSamplerDescriptor new];
    auto state=[device newSamplerStateWithDescriptor:d];
    CHECK(state && !state.label);
    CHECK(!class_conformsToProtocol(xMetalSamplerState.class,@protocol(MTLSamplerState)));
    CHECK(!state.supportArgumentBuffers && state.gpuResourceID._impl);
    CHECK(xMetalResolveResourceID(device,state.gpuResourceID)==state);
    CHECK(!xMetalResolveResourceID(peer,state.gpuResourceID));
    id wrong=[WrongSamplerObject new];
    CHECK(![device newSamplerStateWithDescriptor:wrong]);
    invalid(device,wrong,0);
    invalid(nil,state,0);
    invalid(peer,state,0);
    invalid(device,nil,0);
    invalid(device,state,16);
    invalid(device,state,NSUInteger(UINT32_MAX)+5);
    invalid(device,state,NSUIntegerMax);
    const MTLSamplerAddressMode unsupported[]={MTLSamplerAddressModeMirrorClampToEdge,
                                              MTLSamplerAddressModeClampToBorderColor};
    for (auto mode:unsupported) {
        auto q=[MTLSamplerDescriptor new];
        q.sAddressMode=mode;
        CHECK(![device newSamplerStateWithDescriptor:q]);
        q=[MTLSamplerDescriptor new];
        q.tAddressMode=mode;
        CHECK(![device newSamplerStateWithDescriptor:q]);
        q=[MTLSamplerDescriptor new];
        q.rAddressMode=mode;
        CHECK(![device newSamplerStateWithDescriptor:q]);
    }
#define REJECT(field,value) do { auto q=[MTLSamplerDescriptor new]; q.field=(value); \
    CHECK(![device newSamplerStateWithDescriptor:q]); } while (0)
    REJECT(minFilter,MTLSamplerMinMagFilter(2));
    REJECT(maxAnisotropy,2);
    REJECT(maxAnisotropy,16);
    REJECT(lodBias,16);
    REJECT(lodBias,-17);
    REJECT(lodMinClamp,-0.25f);
    REJECT(lodMaxClamp,-1);
    auto pixel = [MTLSamplerDescriptor new];
    pixel.normalizedCoordinates = NO;
    pixel.mipFilter = MTLSamplerMipFilterLinear;
    CHECK(![device newSamplerStateWithDescriptor:pixel]);
    for (MTLSamplerBorderColor bc : {MTLSamplerBorderColorOpaqueBlack, MTLSamplerBorderColorOpaqueWhite}) {
        auto q = [MTLSamplerDescriptor new];
        q.borderColor = bc;
        CHECK([device newSamplerStateWithDescriptor:q]);
    }
    for (MTLCompareFunction cf : {MTLCompareFunctionLess, MTLCompareFunctionAlways}) {
        auto q = [MTLSamplerDescriptor new];
        q.compareFunction = cf;
        CHECK([device newSamplerStateWithDescriptor:q]);
    }
    for (MTLSamplerReductionMode rm : {MTLSamplerReductionModeMinimum, MTLSamplerReductionModeMaximum}) {
        auto q = [MTLSamplerDescriptor new];
        q.reductionMode = rm;
        CHECK([device newSamplerStateWithDescriptor:q]);
    }
    REJECT(borderColor, MTLSamplerBorderColor(99));
    REJECT(reductionMode, MTLSamplerReductionMode(99));
    d.supportArgumentBuffers=YES;
    auto indirect=[device newSamplerStateWithDescriptor:d];
    CHECK(indirect.supportArgumentBuffers && indirect.gpuResourceID._impl!=state.gpuResourceID._impl);
#undef REJECT
    std::puts("PASS invalid samplers, device-local resource IDs, foreign owner and wide indices");
}

void argumentCapacity(xMetalDevice *device, xMetalDevice *peer)
{
    const auto limit = device.maxArgumentBufferSamplerCount;
    CHECK(limit == 96 && peer.maxArgumentBufferSamplerCount == limit);
    auto d = [MTLSamplerDescriptor new];
    d.supportArgumentBuffers = YES;
    d.lodBias = 16;
    CHECK(![device newSamplerStateWithDescriptor:d]);
    // Distinct Metal configurations can encode the same A840 bias bits.
    constexpr float step = 1.f / 8192.f;
    auto states = [NSMutableArray<xMetalSamplerState *> new];
    for (NSUInteger i = 0; i < limit; ++i) {
        d.lodBias = float(i) * step;
        auto state = [device newSamplerStateWithDescriptor:d];
        CHECK(state.supportArgumentBuffers);
        [states addObject:state];
    }
    d.lodBias = 1;
    CHECK(![device newSamplerStateWithDescriptor:d] && ![peer newSamplerStateWithDescriptor:d]);
    d.supportArgumentBuffers = NO;
    CHECK([device newSamplerStateWithDescriptor:d]);
    d.supportArgumentBuffers = YES;
    d.lodBias = -0.f;
    d.magFilter = MTLSamplerMinMagFilterLinear;
    CHECK(![device newSamplerStateWithDescriptor:d]);
    d.magFilter = MTLSamplerMinMagFilterNearest;
    d.lodAverage = !d.lodAverage;
    CHECK(![device newSamplerStateWithDescriptor:d]);
    d.lodAverage = !d.lodAverage;
    d.label = @"shared quota";
    MTLResourceID previous{};
    @autoreleasepool {
        auto duplicate = [peer newSamplerStateWithDescriptor:d];
        auto original = states.firstObject;
        previous = duplicate.gpuResourceID;
        CHECK([duplicate.label isEqual:d.label] && previous._impl &&
              previous._impl != original.gpuResourceID._impl);
        CHECK(xMetalResolveResourceID(peer, previous) == duplicate &&
              !xMetalResolveResourceID(device, previous));
        [states removeObjectAtIndex:0];
        original = nil;
        d.lodBias = 1;
        CHECK(![device newSamplerStateWithDescriptor:d]);
        CHECK(duplicate.device == peer);
    }
    CHECK(!xMetalResolveResourceID(peer, previous));
    // One free slot, many distinct configurations racing to take it.
    constexpr NSUInteger count = 64;
    xMetalSamplerState *__strong requests[count]{};
    auto results = requests;
    dispatch_apply(count, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^(size_t i) {
        @autoreleasepool {
            auto request = [MTLSamplerDescriptor new];
            request.supportArgumentBuffers = YES;
            request.lodBias = 1.f + float(i) * step;
            results[i] = [(i & 1 ? device : peer) newSamplerStateWithDescriptor:request];
        }
    });
    unsigned accepted = 0;
    for (auto state : requests) accepted += state != nil;
    CHECK(accepted == 1 && states.count == limit - 1);
    std::puts("PASS 96 live argument sampler configurations, device-local IDs, reuse and concurrent admission");
}

void concurrent(xMetalDevice *device)
{
    auto state=[device newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
    CHECK(state);
    dispatch_apply(512,dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^(size_t k) {
        @autoreleasepool {
            const NSUInteger index=k%16;
            FragmentSampler bound;
            CHECK(fragmentSampler(device,state,index,bound));
            bound.index=UINT32_MAX;
            bound.s=SampleWrap::Invalid;
            CHECK(fragmentSampler(device,state,index,bound) && bound.index==index &&
                  bound.s==SampleWrap::ClampToEdge && bound.minFilter==SampleFilter::Nearest);
        }
    });
}
}

int main()
{
    Events events,other;
    __weak xMetalDevice *owner=nil;
    __weak xMetalSamplerState *weak=nil;
    __weak MTLSamplerDescriptor *input=nil;
    @autoreleasepool {
        xMetalSamplerState *last=nil;
        @autoreleasepool {
            auto device=open(events);
            owner=device;
            auto peer=open(other);
            matrix(device);
            renderBox(device);
            @autoreleasepool { negative(device,peer); }
            @autoreleasepool { argumentCapacity(device,peer); }
            @autoreleasepool { argumentCapacity(peer,device); }
            concurrent(device);
            auto d=[MTLSamplerDescriptor new];
            input=d;
            d.label=@"held";
            last=[device newSamplerStateWithDescriptor:d];
            weak=last;
            CHECK(last && !device.currentAllocatedSize);
        }
        CHECK(!input && owner && !events.closes && other.closes==1 && weak==last);
        FragmentSampler out;
        CHECK(fragmentSampler(owner,last,15,out) && out.index==15 && [last.label isEqualToString:@"held"]);
    }
    CHECK(!owner && !weak && events.closes==1 && !events.allocations && !other.allocations &&
          !events.abandoned && !other.abandoned && !events.submissions && !other.submissions);
    std::puts("PASS descriptor released, device retained then freed, 512 concurrent bindings, no BO or submission");
}
