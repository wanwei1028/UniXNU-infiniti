// SPDX-License-Identifier: BSD-2-Clause-Patent
// Arguments are SDK builds of Choices.metal, FixedChoices.metal and Gradients.metal.
#include <atomic>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#ifdef XMETAL_APPLE_REFERENCE
#import <Metal/Metal.h>
#define CHECK(x) do { if (!(x)) { std::fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #x); std::abort(); } } while (0)
using Device = id<MTLDevice>;
using Library = id<MTLLibrary>;
using Function = id<MTLFunction>;
using Values = MTLFunctionConstantValues;
#else
#import <objc/runtime.h>
#import "../xMetalRender.h"
#include "HostChannel.hpp"
#import "../RecordedWork.hpp"
#include "../NativePrograms.hpp"
#include "NativeTransformed.hpp"
#include "xMetalAir.hpp"
#include "xMetalAir2Nir.hpp"
using namespace xmetal::driver;
using namespace xmetal::driver::test;
using Device = xMetalDevice *;
using Library = xMetalLibrary *;
using Function = xMetalFunction *;
using Values = xMetalFunctionConstantValues;

@interface xMetalFunctionConstantValues (Testing)
- (BOOL)snapshot:(xmetal::air::ConstantAssignments &)out;
@end
@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalComputePipelineState (Testing)
- (BOOL)pinPrograms:(BorrowedResources::Programs &)programs;
- (const xmetal::air::Shader *)program;
@end
@interface xMetalRenderPipelineState (Testing)
- (const geometry::VertexLayout *)geometry;
@end
#endif

namespace {
Library load(Device device, const char *path)
{
    NSError *error = nil;
    auto data = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:path]];
    CHECK(data.length);
    auto bytes = dispatch_data_create(data.bytes, data.length, nullptr, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    auto library = [device newLibraryWithData:bytes error:&error];
    CHECK(library && !error && library.type == MTLLibraryTypeExecutable && !library.installName);
    return library;
}

Function get(Library lib, NSString *source, NSString *alias, MTLFunctionConstantValues *values)
{
    auto desc = [MTLFunctionDescriptor functionDescriptor];
    desc.name = source;
    desc.specializedName = alias;
    desc.constantValues = values;
    desc.binaryArchives = @[];
    NSError *error = nil;
    auto function = [lib newFunctionWithDescriptor:desc error:&error];
    CHECK(function && !error && [function.name isEqualToString:alias ?: source]);
    CHECK(!function.functionConstantsDictionary.count && function.options == MTLFunctionOptionNone);
    return function;
}

void compare(Device d, Library fixed, Function function, bool mask, uint32_t word)
{
    NSError *error = nil;
    auto state = [d newComputePipelineStateWithFunction:function error:&error];
    CHECK(state && !error);
#ifdef XMETAL_APPLE_REFERENCE
    (void)fixed;
    auto source = [d newBufferWithLength:256 options:MTLResourceStorageModeShared];
    auto target = [d newBufferWithLength:256 options:MTLResourceStorageModeShared];
    auto from = static_cast<uint32_t *>(source.contents);
    auto to = static_cast<uint32_t *>(target.contents);
    CHECK(from && to);
    for (unsigned i = 0; i < 64; ++i) from[i] = 23 * i;
    auto queue = [d newCommandQueue];
    auto cb = [queue commandBuffer];
    auto e = [cb computeCommandEncoder];
    [e setComputePipelineState:state];
    [e setBuffer:source offset:0 atIndex:0];
    [e setBuffer:target offset:0 atIndex:1];
    [e dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
    [e endEncoding];
    [cb commit];
    [cb waitUntilCompleted];
    CHECK(cb.status == MTLCommandBufferStatusCompleted && !cb.error);
    for (unsigned i = 0; i < 64; ++i) CHECK(to[i] == (mask ? from[i] ^ word : from[i] + word));
#else
    auto expected = [NSString stringWithFormat:@"%@%u", mask ? @"mask" : @"plus", word];
    auto reference = [d newComputePipelineStateWithFunction:[fixed newFunctionWithName:expected] error:&error];
    CHECK(reference && !error && reference.program && state.program);
    for (auto candidate:{reference,state}) {
        BorrowedResources::Programs programs;
        CHECK([candidate pinPrograms:programs] && programs.size()==1 && programs[0]->directBuffers);
    }
    const auto &a = reference.program->binary(), &b = state.program->binary();
    CHECK(a.code_bytes && a.code_bytes == b.code_bytes && !std::memcmp(a.code,b.code,a.code_bytes));
#endif
}

void ushortPairs(Device d, Library lib, Library fixed)
{
    auto templ = [lib newFunctionWithName:@"pairGear"];
    auto c = templ.functionConstantsDictionary[@"offsets"];
    CHECK(templ && templ.functionConstantsDictionary.count==1 && c.required &&
          c.type==MTLDataTypeUShort2 && c.index==18);
    // Check each lane independently, including the high bit and both extrema.
    const uint16_t pairs[][2]={{0,17},{31,0},{65535,118},{6,65535},{32768,33117}};
    const uint32_t expected[]={17,93,115,17,349};
    for (unsigned i=0; i<5; ++i) {
        MTLFunctionConstantValues *values = (i&1) ? [MTLFunctionConstantValues new] : [Values new];
        if (i==4) {
            uint16_t data[][2]={{1,2},{pairs[i][0],pairs[i][1]}};
            [values setConstantValues:data type:MTLDataTypeUShort2 withRange:NSMakeRange(17,2)];
        } else if (i<2) [values setConstantValue:pairs[i] type:MTLDataTypeUShort2 atIndex:18];
        else [values setConstantValue:pairs[i] type:MTLDataTypeUShort2 withName:@"offsets"];
        auto f=get(lib, @"pairGear", nil, values);
        [values reset];
        compare(d, fixed, f, false, expected[i]);
    }
#ifndef XMETAL_APPLE_REFERENCE
    auto values=[Values new];
    NSError *err=nil;
    CHECK(![lib newFunctionWithName:@"pairGear" constantValues:values error:&err] && err);
    for (auto type:{MTLDataTypeUInt, MTLDataTypeShort, MTLDataTypeUChar2, MTLDataTypeUChar4}) {
        [values setConstantValue:pairs[0] type:type atIndex:18];
        err=nil;
        CHECK(![lib newFunctionWithName:@"pairGear" constantValues:values error:&err] && err);
        [values reset];
    }
    [values setConstantValues:pairs type:MTLDataTypeUShort2 withRange:NSMakeRange(18,5)];
    xmetal::air::ConstantAssignments snapshot;
    CHECK([values snapshot:snapshot] && snapshot.size()==5);
    for (unsigned i=0; i<5; ++i) {
        const auto &a=snapshot[i];
        CHECK(a.index==18+i && a.type==xmetal::air::ConstantType::UShort2 &&
              a.bits==(uint32_t(pairs[i][0])|(uint32_t(pairs[i][1])<<16)));
    }
#endif
}

constexpr unsigned count = 12;
struct Results {
    std::atomic<unsigned> seen{0};
    Function functions[count]{};
    dispatch_group_t group = dispatch_group_create();
};

void constants(Device d, Library lib, Library fixed)
{
    // No assignments selects the defined default. A required binding cannot
    // silently become zero, even if another alias with this spelling exists.
    compare(d, fixed, get(lib, @"gear", @"strongGear", nil), false, 17);
    auto missing = [MTLFunctionDescriptor functionDescriptor];
    missing.name = @"strongGear";
    NSError *error = nil;
    CHECK(![lib newFunctionWithDescriptor:missing error:&error] && error);
    auto results = std::make_shared<Results>();
    constexpr uint32_t words[] = {93, 115, 349};
    for (unsigned i = 0; i < count; ++i) @autoreleasepool {
        const auto word = words[i % 3];
        bool mask = (i & 1) != 0;
        auto name = mask ? @"strongGear" : @"gear";
        auto alias = (i & 2) ? nil : @"sameVisibleName";
        MTLFunctionConstantValues *values = i % 4 < 2 ?
            [MTLFunctionConstantValues new] : [Values new];
        if (i < 6) [values setConstantValue:&word type:MTLDataTypeUInt atIndex:2];
        else [values setConstantValue:&word type:MTLDataTypeUInt withName:@"offsetWord"];
        dispatch_group_enter(results->group);
        auto completion = ^(Function output, NSError *err) {
            CHECK(!(results->seen.fetch_or(1u << i) & (1u << i)));
            CHECK(output && !err && output.device == d && !output.functionConstantsDictionary.count);
            CHECK([output.name isEqualToString:alias ?: name]);
            results->functions[i] = output;
            dispatch_group_leave(results->group);
        };
        if (alias) {
            auto request = [MTLFunctionDescriptor functionDescriptor];
            request.name = name;
            request.specializedName = alias;
            request.constantValues = values;
            request.binaryArchives = @[];
            [lib newFunctionWithDescriptor:request completionHandler:completion];
            request.name = @"changed";
            request.specializedName = @"changed";
            [request.constantValues reset];
        } else {
            NSMutableString *mutableName = [name mutableCopy];
            [lib newFunctionWithName:mutableName constantValues:values completionHandler:completion];
            [mutableName setString:@"changed"];
        }
        [values reset];
    }
    CHECK(!dispatch_group_wait(results->group, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC)));
    CHECK(results->seen.load() == (1u << count) - 1);
#ifndef XMETAL_APPLE_REFERENCE
    xMetalComputePipelineState *states[count] = {};
    auto output = states;
    auto inputs = results->functions;
    dispatch_apply(count,dispatch_get_global_queue(QOS_CLASS_DEFAULT,0),^(size_t i) {
        @autoreleasepool {
            output[i] = [d newComputePipelineStateWithFunction:inputs[i] error:nullptr];
            CHECK(output[i].program);
        }
    });
    unsigned unique = 0;
    for (unsigned i=0; i<count; ++i) {
        bool first = true;
        for (unsigned j=0; j<i; ++j) {
            if (states[i].program == states[j].program) {
                CHECK(i%6 == j%6);
                first = false;
            }
        }
        unique += first;
    }
    std::printf("Canonical constant programs %u/%u\n",unique,count);
    CHECK(unique == 6);
#endif
    for (unsigned i = 0; i < count; ++i)
        compare(d, fixed, results->functions[i], i & 1, words[i % 3]);
}

#ifndef XMETAL_APPLE_REFERENCE
void wideConstants()
{
    using namespace xmetal::air;
    auto values = [Values new];
    using Vector = std::array<uint32_t,4>;
    const Vector a{1,0xffffffffu,0x80000000u,0x12345678u};
    const Vector b{1,0xffffffffu,0x80000000u,0x92345678u};
    Vector args[2]{a,b};
    [values setConstantValues:args type:MTLDataTypeUInt4 withRange:NSMakeRange(12,2)];
    [values setConstantValue:&args[1] type:MTLDataTypeUInt4 withName:@"vector"];
    xMetalFunctionConstantValues *frozen = [values copy];
    args[0].fill(0);
    args[1].fill(0);
    [values reset];
    ConstantAssignments result;
    CHECK([frozen snapshot:result] && result.size()==3);
    CHECK(result[0].index==12 && result[0].words()==a);
    CHECK(result[1].index==13 && result[1].words()==b);
    CHECK(result[2].name=="vector" && result[2].words()==b);
    for (const auto &item:result) CHECK(item.type==ConstantType::UInt4);
    CHECK([values snapshot:result] && result.empty());
    const Vector triples[]{a,b};
    [values setConstantValues:triples type:MTLDataTypeFloat3 withRange:NSMakeRange(11,2)];
    [values setConstantValue:&triples[1] type:MTLDataTypeFloat3 withName:@"triple"];
    CHECK([values snapshot:result] && result.size()==3);
    for (const auto &item:result) {
        CHECK(item.type==ConstantType::Float3 && item.bits==a[0]);
        CHECK(item.extra[0]==a[1] && item.extra[1]==a[2] && !item.extra[2]);
    }
    [values reset];
    struct Layout { MTLDataType type; size_t bytes, stride; };
    for (const Layout layout : {
        Layout{MTLDataTypeChar,1,1}, Layout{MTLDataTypeLong,8,8}, Layout{MTLDataTypeULong,8,8},
        Layout{MTLDataTypeHalf2,4,4}, Layout{MTLDataTypeHalf3,6,8}, Layout{MTLDataTypeHalf4,8,8},
        Layout{MTLDataTypeUShort3,6,8}, Layout{MTLDataTypeUShort4,8,8}, Layout{MTLDataTypeShort2,4,4},
        Layout{MTLDataTypeFloat2,8,8}, Layout{MTLDataTypeFloat4,16,16}, Layout{MTLDataTypeInt2,8,8},
        Layout{MTLDataTypeInt3,12,16}, Layout{MTLDataTypeInt4,16,16}, Layout{MTLDataTypeUInt2,8,8},
        Layout{MTLDataTypeUInt3,12,16}}) {
        alignas(16) uint8_t data[32];
        for (unsigned i=0; i<sizeof(data); ++i) data[i]=uint8_t(0x80+i);
        Vector first{}, second{};
        std::memcpy(first.data(),data,layout.bytes);
        std::memcpy(second.data(),data+layout.stride,layout.bytes);
        [values setConstantValues:data type:layout.type withRange:NSMakeRange(8,2)];
        [values setConstantValue:data+layout.stride type:layout.type withName:@"weights"];
        xMetalFunctionConstantValues *copy=[values copy];
        std::memset(data,0,sizeof(data));
        [values reset];
        CHECK([copy snapshot:result] && result.size()==3);
        CHECK(result[0].index==8 && result[0].words()==first);
        CHECK(result[1].index==9 && result[1].words()==second);
        CHECK(result[2].index==UINT32_MAX && result[2].name=="weights" && result[2].words()==second);
        for (const auto &item:result) CHECK(MTLDataType(item.type)==layout.type);
    }
    [values setConstantValue:&a type:MTLDataType(256+MTLDataTypeHalf3) atIndex:8];
    CHECK(![values snapshot:result] && result.empty());
    [values reset];
    [values setConstantValues:args type:MTLDataTypeUInt4 withRange:NSMakeRange(UINT16_MAX,2)];
    CHECK(![values snapshot:result] && result.empty());
}

void invalid(Library lib)
{
    auto request = [MTLFunctionDescriptor functionDescriptor];
    request.name = @"gear";
    request.options = MTLFunctionOptionCompileToBinary;
    NSError *error = nil;
    CHECK(![lib newFunctionWithDescriptor:request error:&error] && error &&
          [error.domain isEqual:MTLLibraryErrorDomain] && error.code == MTLLibraryErrorUnsupported);
    auto absent = [MTLFunctionDescriptor functionDescriptor];
    absent.name = @"noSuchKernel";
    error = nil;
    CHECK(![lib newFunctionWithDescriptor:absent error:&error] && error &&
          [error.domain isEqual:MTLLibraryErrorDomain] && error.code == MTLLibraryErrorFunctionNotFound);
    error = nil;
    CHECK(![lib newFunctionWithName:@"noSuchKernel" constantValues:[Values new] error:&error] && error &&
          [error.domain isEqual:MTLLibraryErrorDomain] && error.code == MTLLibraryErrorFunctionNotFound);
    error = nil;
    CHECK(![lib newFunctionWithName:@"" constantValues:[Values new] error:&error] && error &&
          [error.domain isEqual:MTLLibraryErrorDomain] && error.code == MTLLibraryErrorUnsupported);
    error = nil;
    CHECK(![lib newFunctionWithName:@"strongGear" constantValues:[MTLFunctionConstantValues new] error:&error] && error &&
          [error.domain isEqual:MTLLibraryErrorDomain] && error.code == MTLLibraryErrorCompileFailure);
    auto done = dispatch_group_create();
    auto n = std::make_shared<std::atomic<unsigned>>(0);
    auto expectCode = [&](MTLLibraryError code) {
        return ^(Function f, NSError *err) {
            CHECK(!f && err && [err.domain isEqual:MTLLibraryErrorDomain] && err.code == NSInteger(code));
            ++*n;
            dispatch_group_leave(done);
        };
    };
    for (unsigned i = 0; i < 5; ++i) dispatch_group_enter(done);
    [lib newFunctionWithDescriptor:request completionHandler:expectCode(MTLLibraryErrorUnsupported)];
    request.options = MTLFunctionOptionNone;
    request.name = @"strongGear";
    [lib newFunctionWithDescriptor:request completionHandler:expectCode(MTLLibraryErrorCompileFailure)];
    [lib newFunctionWithDescriptor:absent completionHandler:expectCode(MTLLibraryErrorFunctionNotFound)];
    [lib newFunctionWithName:@"missing" constantValues:[Values new] completionHandler:expectCode(MTLLibraryErrorFunctionNotFound)];
    [lib newFunctionWithName:@"strongGear" constantValues:[MTLFunctionConstantValues new] completionHandler:expectCode(MTLLibraryErrorCompileFailure)];
    CHECK(!dispatch_group_wait(done, dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC)));
    CHECK(n->load() == 5);
}

void pipelineLibrarySPI(Device d, Library lib, Library fixed)
{
    SEL syncSel = @selector(newFunctionWithName:constantValues:pipelineLibrary:error:);
    SEL asyncSel = @selector(newFunctionWithName:constantValues:pipelineLibrary:completionHandler:);
    for (Class cls : {lib.class, (Class)objc_getClass("xMetal4MLLibrary")}) {
        CHECK(cls != Nil);
        Method syncM = class_getInstanceMethod(cls, syncSel);
        Method asyncM = class_getInstanceMethod(cls, asyncSel);
        CHECK(syncM && asyncM);
        const char *syncEnc = method_getTypeEncoding(syncM);
        const char *asyncEnc = method_getTypeEncoding(asyncM);
        CHECK(syncEnc && !std::strcmp(syncEnc, "@48@0:8@16@24@32^@40"));
        CHECK(asyncEnc && !std::strcmp(asyncEnc, "v48@0:8@16@24@32@?40"));
    }

    NSError *error = nil;
    auto gearDefault = [lib newFunctionWithName:@"gear" constantValues:nil pipelineLibrary:nil error:&error];
    CHECK(gearDefault && !error && [gearDefault.name isEqualToString:@"gear"]);
    CHECK(gearDefault.device == d && !gearDefault.functionConstantsDictionary.count);
    compare(d, fixed, gearDefault, false, 17);

    auto values = [Values new];
    uint32_t word = 93;
    [values setConstantValue:&word type:MTLDataTypeUInt atIndex:2];
    error = nil;
    auto strongSync = [lib newFunctionWithName:@"strongGear" constantValues:values pipelineLibrary:[NSObject new] error:&error];
    CHECK(strongSync && !error && [strongSync.name isEqualToString:@"strongGear"]);
    CHECK(strongSync.device == d && !strongSync.functionConstantsDictionary.count);
    compare(d, fixed, strongSync, true, 93);

    error = nil;
    CHECK(![lib newFunctionWithName:@"strongGear" constantValues:nil pipelineLibrary:nil error:&error] && error &&
          [error.domain isEqual:MTLLibraryErrorDomain] && error.code == MTLLibraryErrorCompileFailure);
    error = nil;
    CHECK(![lib newFunctionWithName:@"noSuchKernel" constantValues:nil pipelineLibrary:nil error:&error] && error &&
          [error.domain isEqual:MTLLibraryErrorDomain] && error.code == MTLLibraryErrorFunctionNotFound);

    struct AsyncOut {
        std::atomic<unsigned> seen{0};
        Function gear = nil;
        Function strong = nil;
    };
    auto out = std::make_shared<AsyncOut>();
    auto group = dispatch_group_create();
    dispatch_group_enter(group);
    [lib newFunctionWithName:@"gear" constantValues:nil pipelineLibrary:nil completionHandler:^(Function fn, NSError *err) {
        CHECK(!(out->seen.fetch_or(1u) & 1u));
        CHECK(fn && !err && fn.device == d && [fn.name isEqualToString:@"gear"] && !fn.functionConstantsDictionary.count);
        out->gear = fn;
        dispatch_group_leave(group);
    }];

    [values reset];
    word = 349;
    [values setConstantValue:&word type:MTLDataTypeUInt atIndex:2];
    NSMutableString *mutableName = [@"strongGear" mutableCopy];
    dispatch_group_enter(group);
    [lib newFunctionWithName:mutableName constantValues:values pipelineLibrary:[NSObject new] completionHandler:^(Function fn, NSError *err) {
        CHECK(!(out->seen.fetch_or(2u) & 2u));
        CHECK(fn && !err && fn.device == d && [fn.name isEqualToString:@"strongGear"] && !fn.functionConstantsDictionary.count);
        out->strong = fn;
        dispatch_group_leave(group);
    }];
    [mutableName setString:@"changed"];
    word = 93;
    [values setConstantValue:&word type:MTLDataTypeUInt atIndex:2];
    [values reset];

    CHECK(!dispatch_group_wait(group, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC)));
    CHECK(out->seen.load() == 3u);
    compare(d, fixed, out->gear, false, 17);
    compare(d, fixed, out->strong, true, 349);
    std::puts("Checked pipelineLibrary SPI selectors and encodings");
}
#endif

void paintKernel(Device d, Library lib, Library fixed)
{
    auto templ = [lib newFunctionWithName:@"paint_kernel"];
    CHECK(templ && templ.functionConstantsDictionary.count == 2);
    auto maskConst = templ.functionConstantsDictionary[@"optionalMask"];
    auto biasConst = templ.functionConstantsDictionary[@"optionalBias"];
    CHECK(maskConst && !maskConst.required && maskConst.type == MTLDataTypeBool && maskConst.index == 21);
    CHECK(biasConst && !biasConst.required && biasConst.type == MTLDataTypeUInt && biasConst.index == 22);
    auto checkCase = [&](Function fn, NSString *expectedName, bool xorMask, uint32_t bias) {
        NSError *error = nil;
        auto state = [d newComputePipelineStateWithFunction:fn error:&error];
        CHECK(state && !error);
#ifdef XMETAL_APPLE_REFERENCE
        (void)fixed; (void)expectedName;
        auto source = [d newBufferWithLength:256 options:MTLResourceStorageModeShared];
        auto target = [d newBufferWithLength:256 options:MTLResourceStorageModeShared];
        auto from = static_cast<uint32_t *>(source.contents);
        auto to = static_cast<uint32_t *>(target.contents);
        CHECK(from && to);
        for (unsigned i = 0; i < 64; ++i) from[i] = 23 * i;
        auto queue = [d newCommandQueue];
        auto cb = [queue commandBuffer];
        auto e = [cb computeCommandEncoder];
        [e setComputePipelineState:state];
        [e setBuffer:source offset:0 atIndex:0];
        [e setBuffer:target offset:0 atIndex:1];
        [e dispatchThreadgroups:MTLSizeMake(1, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
        [e endEncoding];
        [cb commit];
        [cb waitUntilCompleted];
        CHECK(cb.status == MTLCommandBufferStatusCompleted && !cb.error);
        for (unsigned i = 0; i < 64; ++i) {
            uint32_t v = from[i];
            if (xorMask) v ^= 0xffu;
            v += bias;
            CHECK(to[i] == v);
        }
#else
        (void)xorMask; (void)bias;
        auto reference = [d newComputePipelineStateWithFunction:[fixed newFunctionWithName:expectedName] error:&error];
        CHECK(reference && !error && reference.program && state.program);
        const auto &a = reference.program->binary(), &b = state.program->binary();
        CHECK(a.code_bytes && a.code_bytes == b.code_bytes && !std::memcmp(a.code, b.code, a.code_bytes));
#endif
    };
    checkCase(get(lib, @"paint_kernel", nil, nil), @"paintEmpty", false, 0);
    auto values = [Values new];
    checkCase(get(lib, @"paint_kernel", nil, values), @"paintEmpty", false, 0);
    bool mask = true;
    [values setConstantValue:&mask type:MTLDataTypeBool atIndex:21];
    checkCase(get(lib, @"paint_kernel", nil, values), @"paintMask", true, 0);
    uint32_t bias = 5;
    [values setConstantValue:&bias type:MTLDataTypeUInt atIndex:22];
    checkCase(get(lib, @"paint_kernel", nil, values), @"paintFull", true, 16);
}

void render(Device d, Library lib)
{
    // The two stages intentionally share a display name. Different target
    // formats must survive pipeline creation independently.
    auto v = get(lib, @"panel32", @"renamed", nil);
    auto f = get(lib, @"border32", @"renamed", [MTLFunctionConstantValues new]);
    CHECK(v.functionType == MTLFunctionTypeVertex && f.functionType == MTLFunctionTypeFragment);
#ifndef XMETAL_APPLE_REFERENCE
    xMetalRenderPipelineState *keep[2] = {};
#endif
    for (unsigned i = 0; i < 2; ++i) {
        auto format = i ? MTLPixelFormatBGRA8Unorm : MTLPixelFormatRGBA8Unorm;
#ifdef XMETAL_APPLE_REFERENCE
        auto p = [MTLRenderPipelineDescriptor new];
        p.colorAttachments[0].pixelFormat = format;
        p.colorAttachments[1].pixelFormat = MTLPixelFormatRGBA8Unorm;
#else
        auto p = [xMetalRenderPipelineDescriptor new];
        p.colorPixelFormat = format;
        p.secondaryColorPixelFormat = MTLPixelFormatRGBA8Unorm;
#endif
        p.vertexFunction = v;
        p.fragmentFunction = f;
        auto layout = [MTLVertexDescriptor vertexDescriptor];
        layout.attributes[0].format = MTLVertexFormatFloat4;
        layout.attributes[1].format = MTLVertexFormatFloat2;
        layout.attributes[1].offset = 16;
        layout.attributes[3].format = MTLVertexFormatFloat4;
        layout.attributes[3].offset = 24;
        layout.layouts[0].stride = 40 + i * 8;
        p.vertexDescriptor = layout;
        NSError *error = nil;
        auto state = [d newRenderPipelineStateWithDescriptor:p error:&error];
        CHECK(state && !error && state.device == d);
#ifndef XMETAL_APPLE_REFERENCE
        keep[i] = state;
#endif
    }
#ifndef XMETAL_APPLE_REFERENCE
    CHECK(keep[0].colorPixelFormat == MTLPixelFormatRGBA8Unorm && keep[1].colorPixelFormat == MTLPixelFormatBGRA8Unorm);
    CHECK(keep[0].geometry && keep[1].geometry);
    CHECK(keep[0].geometry->attributes[0].stride == 40 && keep[1].geometry->attributes[0].stride == 48);
#endif
}
}

int main(int argc, char **argv)
{
    @autoreleasepool {
        CHECK(argc == 4);
#ifdef XMETAL_APPLE_REFERENCE
        auto d = MTLCreateSystemDefaultDevice();
#else
        static Events events;
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::make_unique<HostChannel>(events), session));
        auto d = [[xMetalDevice alloc] initWithSession:std::move(session)];
#endif
        auto choices = load(d, argv[1]);
        auto fixed = load(d, argv[2]);
        auto draw = load(d, argv[3]);
#ifndef XMETAL_APPLE_REFERENCE
        wideConstants();
        invalid(choices);
        CHECK(!events.allocations);
#endif
        constants(d, choices, fixed);
        ushortPairs(d, choices, fixed);
        paintKernel(d, choices, fixed);
#ifndef XMETAL_APPLE_REFERENCE
        pipelineLibrarySPI(d, choices, fixed);
#endif
        render(d, draw);
#ifdef XMETAL_APPLE_REFERENCE
        std::puts("PASS Metal function reference, 1152 results, two render formats");
#else
        CHECK(!events.submissions);
        std::puts("PASS xMetal descriptors, 12 async + 1 default + 5 ushort2 + 4 paint_kernel binaries, two render formats");
#endif
    }
    return 0;
}
