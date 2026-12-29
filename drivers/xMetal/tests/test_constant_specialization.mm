// SPDX-License-Identifier: BSD-2-Clause-Patent
// Two separate executables share input values and expected signatures.
// The reference executable only links SDK frameworks. The xMetal one
// never opens a live device or submits a packet.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <initializer_list>
#ifndef XMETAL_APPLE_REFERENCE
#define XMETAL_APPLE_REFERENCE 0
#endif
#if XMETAL_APPLE_REFERENCE
#define CHECK(c) do { if (!(c)) { std::fprintf(stderr,"%d: %s\n",__LINE__,#c); std::abort(); } } while (0)
using Device = id<MTLDevice>;
using Library = id<MTLLibrary>;
using Function = id<MTLFunction>;
using Values = MTLFunctionConstantValues;
#else
#import "../xMetalLibrary.h"
#include "HostChannel.hpp"
#include "../NativeCompute.hpp"
#include "../NativePrograms.hpp"
#include "xMetalAir.hpp"
#include "xMetalAir2Nir.hpp"
using namespace xmetal::driver;
using namespace xmetal::driver::test;
using Device = xMetalDevice *;
using Library = xMetalLibrary *;
using Function = xMetalFunction *;
using Values = xMetalFunctionConstantValues;
@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalComputePipelineState (Testing)
- (const xmetal::air::Shader *)program;
@end
namespace xmetal::driver {
IOReturn openDevice(std::shared_ptr<Session> &) { std::abort(); }
}
#endif

namespace {
Library load(Device device, NSString *dir, NSString *name)
{
    NSError *error=nil;
    auto path=[dir stringByAppendingPathComponent:[name stringByAppendingPathExtension:@"metallib"]];
#if XMETAL_APPLE_REFERENCE
    auto library=[device newLibraryWithURL:[NSURL fileURLWithPath:path] error:&error];
#else
    auto bytes=[NSMutableData dataWithContentsOfFile:path];
    CHECK(bytes.length>88);
    auto data=dispatch_data_create(bytes.bytes,bytes.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    auto library=[device newLibraryWithData:data error:&error];
    std::memset(bytes.mutableBytes,0,bytes.length);
#endif
    CHECK(library && !error);
    return library;
}

void set(Values *values, unsigned mode)
{
    uint32_t a=mode==1?0:115, b=349, c=93;
    bool gate=!(mode&1), flip=false;
    uint8_t kind=7, pair[2]={27,99}, four[4]={12,13,14,15};
    if (mode) {
        [values setConstantValue:&gate type:MTLDataTypeBool atIndex:0];
        [values setConstantValue:&kind type:MTLDataTypeUChar atIndex:6];
    }
    if (mode==1 || mode==3 || mode==5) [values setConstantValue:&a type:MTLDataTypeUInt atIndex:2];
    if (mode>=2 && mode<=6) [values setConstantValue:&b type:MTLDataTypeUInt withName:@"offsetWord"];
    if (mode==4 || mode==5) [values setConstantValue:&c type:MTLDataTypeUInt atIndex:2];
    if (mode==6) [values setConstantValue:&a type:MTLDataTypeUInt withName:@"offsetWord"];
    if (mode==7) [values setConstantValues:&c type:MTLDataTypeUInt withRange:NSMakeRange(2,1)];
    if (mode>=5) {
        [values setConstantValue:pair type:MTLDataTypeUChar2 atIndex:9];
        [values setConstantValue:four type:MTLDataTypeUChar4 withName:@"controls"];
        [values setConstantValue:&flip type:MTLDataTypeBool atIndex:20];
    }
}

Function specialize(Library library, NSString *name, Values *values)
{
    NSError *error=nil;
    Values *copy=[values copy];
    [values reset];
    auto f=[library newFunctionWithName:name constantValues:copy error:&error];
    [copy reset];
    CHECK(f && !error && [f.name isEqualToString:name] && f.functionConstantsDictionary.count==0);
    return f;
}

void attributes(Function f, unsigned slots)
{
    CHECK(f.functionType==MTLFunctionTypeVertex && f.vertexAttributes.count==f.stageInputAttributes.count);
    for (NSUInteger i=0;i<f.vertexAttributes.count;++i) {
        auto a=f.vertexAttributes[i];
        auto b=f.stageInputAttributes[i];
        CHECK(a.attributeIndex<32 && a.attributeIndex==b.attributeIndex && a.active && b.active &&
              a.attributeType==MTLDataTypeFloat4 && b.attributeType==a.attributeType &&
              [a.name isEqualToString:b.name]);
        unsigned bit=1u<<a.attributeIndex;
        CHECK(slots&bit);
        slots&=~bit;
    }
    CHECK(!slots);
}

void branches(Device device, NSString *dir)
{
    auto library=load(device,dir,@"ChoiceBranch");
#if !XMETAL_APPLE_REFERENCE
    auto bytes=[NSData dataWithContentsOfFile:[dir stringByAppendingPathComponent:@"ChoiceBranch.metallib"]];
#endif
    std::printf("branch-signatures=");
    for (int a : {-1,0,1}) for (int b : {-1,0,7,12}) for (int c : {-1,3,17})
    for (int d : {-1,0,1}) @autoreleasepool {
        auto v=[Values new];
        const bool primary=a>0, option=d>0;
        const uint8_t width=uint8_t(b), taps=uint8_t(c);
        if (a>=0) [v setConstantValue:&primary type:MTLDataTypeBool atIndex:17];
        if (b>=0) [v setConstantValue:&width type:MTLDataTypeUChar atIndex:18];
        if (c>=0) [v setConstantValue:&taps type:MTLDataTypeUChar atIndex:19];
        if (d>=0) [v setConstantValue:&option type:MTLDataTypeBool atIndex:20];
        NSError *error=nil;
        auto f=[library newFunctionWithName:@"selectPoint" constantValues:v error:&error];
        CHECK(f && !error && !f.functionConstantsDictionary.count);
        if (a>=0 && b>=0 && c>=0 && d>=0) {
            const bool enabled=(primary && width>5 && width+taps>14) ? option :
                ((width==7 && taps==3) || (option && taps<10 && taps+width<12));
            CHECK(f.vertexAttributes.count==1u+enabled);
        }
        CHECK(f.vertexAttributes.count==1 || f.vertexAttributes.count==2);
        const unsigned expected=f.vertexAttributes.count==1?1u:3u;
        attributes(f,expected);
#if !XMETAL_APPLE_REFERENCE
        CHECK(f.variant);
        xmetal::air::v2::Options options;
        options.constants=f.variant->bindings;
        std::string reason;
        auto exe=xmetal::air::v2::compile(static_cast<const uint8_t *>(bytes.bytes),bytes.length,
                                           "selectPoint",options,reason);
        if (!exe) std::fprintf(stderr,"[%d,%d,%d,%d] %s\n",a,b,c,d,reason.c_str());
        CHECK(exe && exe->specialization());
        const auto &code=exe->binary();
        CHECK(code.code && code.code_bytes && code.chip_id==XMETAL_A840_CHIP_ID &&
              code.stage==XMETAL_STAGE_VERTEX && code.instruction_count && code.input_count==f.vertexAttributes.count);
        unsigned slots=0;
        for (const auto &binding : exe->bindings())
            if (binding.resource==xmetal::air::v2::Resource::VertexAttribute) {
                CHECK(binding.index<=1);
                slots|=1u<<binding.index;
            }
        CHECK(slots==expected);
#endif
        std::putchar('0'+int(f.vertexAttributes.count));
    }
    std::puts("");
}

void predicates(Library choices, Library gates)
{
    for (unsigned i=1;i<8;++i) {
        auto v=[Values new];
        set(v,i);
        attributes(specialize(choices,@"accessory",v),i&1?1u:9u);
    }
    for (NSString *name in @[@"bytes",@"bools"]) {
        for (unsigned i=0;i<4;++i) {
            auto v=[Values new];
            bool gate=i>1;
            uint8_t side=i==3?123:i>1;
            if (i) {
                [v setConstantValue:&gate type:MTLDataTypeBool atIndex:1];
                [v setConstantValue:&side type:MTLDataTypeUChar atIndex:2];
            }
            const unsigned byteSlots[]={1,3,5,5}, boolSlots[]={17,5,27,27};
            attributes(specialize(gates,name,v),([name isEqualToString:@"bytes"]?byteSlots:boolSlots)[i]);
        }
    }
}

#if XMETAL_APPLE_REFERENCE
void execute(Device device, Function f, unsigned index, unsigned mode)
{
    const uint32_t delta[]={17,0,349,115,93,93,115,93};
    const uint32_t mixed[]={0,64,413,179,157,160,182,160};
    NSError *error=nil;
    auto state=[device newComputePipelineStateWithFunction:f error:&error];
    CHECK(state && !error);
    auto src=[device newBufferWithLength:256 options:MTLResourceStorageModeShared];
    auto dst=[device newBufferWithLength:256 options:MTLResourceStorageModeShared];
    auto q=[device newCommandQueue];
    auto command=[q commandBuffer];
    auto encoder=[command computeCommandEncoder];
    CHECK(src && dst && q && command && encoder);
    for (uint32_t j=0;j<64;++j) static_cast<uint32_t *>(src.contents)[j]=j*0x42108421u;
    [encoder setComputePipelineState:state];
    [encoder setBuffer:src offset:0 atIndex:0];
    [encoder setBuffer:dst offset:0 atIndex:1];
    [encoder dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
    [encoder endEncoding];
    [command commit];
    [command waitUntilCompleted];
    CHECK(!command.error && command.status==MTLCommandBufferStatusCompleted);
    for (uint32_t j=0;j<64;++j) {
        const uint32_t x=j*0x42108421u;
        const uint32_t expected=index==0 ? x+delta[mode] : index==1 ? x^delta[mode] :
                                (x^(mode&1?33u:255u))+mixed[mode];
        CHECK(static_cast<uint32_t *>(dst.contents)[j]==expected);
    }
}
#else
xMetalComputePipelineState *pipeline(Device device, Function f)
{
    NSError *error=nil;
    auto state=[device newComputePipelineStateWithFunction:f error:&error];
    CHECK(state && !error && state.program && NativeCompute::supports(*state.program));
    return state;
}
bool same(xMetalComputePipelineState *a, xMetalComputePipelineState *b)
{
    const auto &lhs=a.program->binary(), &rhs=b.program->binary();
    return lhs.code_bytes && lhs.code_bytes==rhs.code_bytes && !std::memcmp(lhs.code,rhs.code,lhs.code_bytes);
}
void negative(Device device, Library library, Library fixed)
{
    NSError *error=nil;
    auto templ=[library newFunctionWithName:@"gear"];
    CHECK(templ.functionConstantsDictionary.count==1);
    CHECK(![device newComputePipelineStateWithFunction:templ error:&error] && error);
    auto sdk=[MTLFunctionConstantValues new];
    auto fallback=[fixed newFunctionWithName:@"plus17" constantValues:sdk error:&error];
    CHECK(fallback && !error);
    auto defaultGear=[library newFunctionWithName:@"gear" constantValues:sdk error:&error];
    CHECK(defaultGear && !error && same(pipeline(device,defaultGear),pipeline(device,fallback)));
    const float invalidType=1.0f;
    [sdk setConstantValue:&invalidType type:MTLDataTypeFloat atIndex:2];
    CHECK(![library newFunctionWithName:@"gear" constantValues:sdk error:&error] && error);
    [sdk reset];
    auto values=[Values new];
    auto deny=[&](NSString *name) {
        NSError *e=nil;
        CHECK(![library newFunctionWithName:name constantValues:values error:&e] && e);
        [values reset];
    };
    deny(@"strongGear");
    deny(@"mixedGear");
    deny(@"missing");
    uint32_t n=1;
    [values setConstantValue:&n type:MTLDataTypeUChar atIndex:2];
    deny(@"gear");
    [values setConstantValue:&n type:MTLDataTypeUInt withName:@"mode"];
    deny(@"mixedGear");
    [values setConstantValue:&n type:MTLDataTypeFloat atIndex:2];
    deny(@"gear");
    [values setConstantValues:&n type:MTLDataTypeUInt withRange:NSMakeRange(UINT16_MAX,2)];
    deny(@"gear");
    [values setConstantValue:&n type:MTLDataTypeUInt atIndex:NSUIntegerMax];
    deny(@"gear");
    [values setConstantValue:&n type:MTLDataTypeUInt withName:@""];
    deny(@"gear");
    uint8_t invalid=2;
    [values setConstantValue:&invalid type:MTLDataTypeBool atIndex:0];
    deny(@"accessory");
    uint32_t range[3]={111,93,222};
    [values setConstantValues:range type:MTLDataTypeUInt withRange:NSMakeRange(1,3)];
    auto f=specialize(library,@"gear",values);
    auto ref=pipeline(device,[fixed newFunctionWithName:@"plus93"]);
    auto shared=pipeline(device,f);
    CHECK(same(shared,ref));
    [sdk setConstantValues:range type:MTLDataTypeUInt withRange:NSMakeRange(1,3)];
    auto ranged=[library newFunctionWithName:@"gear" constantValues:sdk error:&error];
    CHECK(ranged && !error && pipeline(device,ranged).program==shared.program);
    dispatch_apply(32,dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^(size_t i) {
        @autoreleasepool {
            auto active=pipeline(device,f);
            CHECK(active.program==shared.program);
            auto local=[Values new];
            set(local,unsigned(i%8));
            auto key=specialize(library,@"gear",local);
            CHECK(same(pipeline(device,key),ref)==(i%8==4 || i%8==5 || i%8==7));
        }
    });
}
#endif

void optionalPredicates(Library library)
{
    std::printf("optional-signatures=");
    for (int a : {-1,0,3,17}) for (int b : {-1,0,3,17}) for (int c : {-1,0,1}) @autoreleasepool {
        auto values=[Values new];
        uint8_t x=uint8_t(a),y=uint8_t(b);
        bool enabled=c>0;
        if (a>=0) [values setConstantValue:&x type:MTLDataTypeUChar atIndex:3];
        if (b>=0) [values setConstantValue:&y type:MTLDataTypeUChar atIndex:4];
        if (c>=0) [values setConstantValue:&enabled type:MTLDataTypeBool atIndex:5];
        auto f=specialize(library,@"probes",values);
#if !XMETAL_APPLE_REFERENCE
        CHECK(f.variant);
        const auto &bound=f.variant->bindings;
        const int inputs[]{a,b,c};
        size_t n=0;
        for (unsigned i=0;i<3;++i) if (inputs[i]>=0) {
            CHECK(n<bound.size() && bound[n].index==i+3 && bound[n].bits==uint32_t(inputs[i]));
            ++n;
        }
        CHECK(n==bound.size());
#endif
        unsigned slots=0;
        for (MTLVertexAttribute *attr in f.vertexAttributes) {
            CHECK(attr.attributeIndex<=10);
            slots|=1u<<attr.attributeIndex;
        }
        CHECK(slots&1);
        attributes(f,slots);
        std::printf("%03x",slots);
    }
    std::putchar('\n');
}

void run(Device device, NSString *dir)
{
    auto library=load(device,dir,@"Choices");
    predicates(library,load(device,dir,@"Gates"));
    branches(device,dir);
    optionalPredicates(load(device,dir,@"OptionalPredicates"));
#if !XMETAL_APPLE_REFERENCE
    auto fixed=load(device,dir,@"FixedChoices");
    const char *golden[][8]={
        {"plus17","copyWord","plus349","plus115","plus93","plus93","plus115","plus93"},
        {nullptr,"copyWord","mask349","mask115","mask93","mask93","mask115","mask93"},
        {nullptr,"oddMissing","evenNamed","oddIndexed","evenIndexed","oddComplete","evenComplete","oddComplete"}
    };
    negative(device,library,fixed);
    auto live=[NSMutableArray<xMetalComputePipelineState *> array];
#endif
    auto names=@[@"gear",@"strongGear",@"mixedGear"];
    unsigned count=0;
    for (unsigned k=0;k<3;++k) for (unsigned m=k?1:0;m<8;++m) @autoreleasepool {
        auto values=[Values new];
        set(values,m);
        auto f=specialize(library,names[k],values);
        CHECK(f.functionType==MTLFunctionTypeKernel);
#if XMETAL_APPLE_REFERENCE
        execute(device,f,k,m);
#else
        auto current=pipeline(device,f);
        auto direct=pipeline(device,[fixed newFunctionWithName:@(golden[k][m])]);
        CHECK(same(current,direct));
        [live addObject:current];
#endif
        ++count;
    }
    CHECK(count==22);
#if XMETAL_APPLE_REFERENCE
    std::puts("PASS Apple SDK on Mac GPU, 15 vertex signatures, 22 kernels x 64 lanes");
#else
    CHECK(live.count==22 && !same(live[0],live[1]) && same(live[4],live[7]));
    std::puts("PASS xMetal host, 108 A840 vertex binaries, 22 kernels match fixed MSL, negative and concurrent cases");
#endif
}
}
int main(int argc, char **argv)
{
    CHECK(argc==2);
#if XMETAL_APPLE_REFERENCE
    @autoreleasepool { run(MTLCreateSystemDefaultDevice(),@(argv[1])); }
#else
    Events events;
    @autoreleasepool {
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::make_unique<HostChannel>(events),session));
        run([[xMetalDevice alloc] initWithSession:std::move(session)],@(argv[1]));
    }
    CHECK(!events.submissions && !events.waits && !events.abandoned);
#endif
}
