// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import <objc/runtime.h>
#include "HostChannel.hpp"

using namespace xmetal::driver;
using namespace xmetal::driver::test;

@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

namespace xmetal::driver {
// This test has no IOService or UserClient transport.
IOReturn openDevice(std::shared_ptr<Session> &) { std::abort(); }
}

namespace {
xMetalDevice *makeDevice(Events &events)
{
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::make_unique<HostChannel>(events),session));
    return [[xMetalDevice alloc] initWithSession:std::move(session)];
}

xMetalLibrary *load(xMetalDevice *device,NSString *path)
{
    auto bytes=[NSMutableData dataWithContentsOfFile:path];
    CHECK(bytes.length>88);
    auto data=dispatch_data_create(bytes.bytes,bytes.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    NSError *error=nil;
    auto lib=[device newLibraryWithData:data error:&error];
    CHECK(lib && !error);
    std::memset(bytes.mutableBytes,0,bytes.length);
    return lib;
}

id<MTLLibrary> reference(id<MTLDevice> device,NSString *path)
{
    NSError *error=nil;
    auto library=[device newLibraryWithURL:[NSURL fileURLWithPath:path] error:&error];
    CHECK(library && !error);
    return library;
}

void publicMethods()
{
    auto cls=xMetalFunction.class;
    auto proto=@protocol(MTLFunction);
    CHECK(!class_conformsToProtocol(cls,proto));
    unsigned count=0;
    auto list=protocol_copyMethodDescriptionList(proto,YES,YES,&count);
    CHECK(list && count==13);
    for (unsigned i=0;i<count;++i) {
        auto method=class_getInstanceMethod(cls,list[i].name);
        CHECK(method && list[i].types && !std::strcmp(list[i].types,method_getTypeEncoding(method)));
    }
    std::free(list);
    std::puts("PASS 13 runtime selector encodings, no MTLFunction declaration");
}

template<class Array>
void attributes(Array actual,Array expected)
{
    CHECK(bool(actual)==bool(expected) && actual.count==expected.count);
    for (NSUInteger i=0;i<actual.count;++i) {
        auto a=actual[i], b=expected[i];
        CHECK([a.name isEqualToString:b.name] && a.attributeIndex==b.attributeIndex &&
              a.attributeType==b.attributeType && a.active==b.active &&
              a.patchData==b.patchData && a.patchControlPointData==b.patchControlPointData);
    }
}

// Run only Apple-compiled, self-authored macOS test kernels on the Apple
// device. The xMetal session remains connected exclusively to HostChannel.
uint32_t appleValue(id<MTLDevice> device,id<MTLFunction> function)
{
    NSError *error=nil;
    auto state=[device newComputePipelineStateWithFunction:function error:&error];
    CHECK(state && !error);
    auto result=[device newBufferWithLength:sizeof(uint32_t) options:MTLResourceStorageModeShared];
    auto queue=[device newCommandQueue];
    auto command=[queue commandBuffer];
    auto encoder=[command computeCommandEncoder];
    CHECK(result && queue && command && encoder);
    [encoder setComputePipelineState:state];
    [encoder setBuffer:result offset:0 atIndex:0];
    [encoder dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(1,1,1)];
    [encoder endEncoding];
    [command commit];
    [command waitUntilCompleted];
    CHECK(command.status==MTLCommandBufferStatusCompleted && !command.error);
    return *static_cast<const uint32_t *>(result.contents);
}

void constantReflection(xMetalFunction *f,id<MTLFunction> ref)
{
    CHECK(f && ref && [f.name isEqualToString:ref.name] && f.functionType==ref.functionType);
    auto actual=f.functionConstantsDictionary;
    auto expected=ref.functionConstantsDictionary;
    CHECK(actual && expected && actual.count==expected.count);
    for (NSString *name in expected) {
        auto a=actual[name], b=expected[name];
        CHECK(a && [a isKindOfClass:MTLFunctionConstant.class] && [a.name isEqualToString:b.name] &&
              a.type==b.type && a.index==b.index && a.required==b.required);
    }
    attributes(f.vertexAttributes,ref.vertexAttributes);
    attributes(f.stageInputAttributes,ref.stageInputAttributes);
}

void declarations(xMetalLibrary *library,id<MTLLibrary> reference)
{
    auto device=library.device;
    auto apple=reference.device;
    CHECK(library.functionNames.count==5 && reference.functionNames.count==5);
    auto values=[MTLFunctionConstantValues new];
    auto specialize=[&](NSString *name) {
        NSError *error=nil;
        auto function=[reference newFunctionWithName:name constantValues:values error:&error];
        CHECK(function && !error && !function.functionConstantsDictionary.count);
        auto active=[library newFunctionWithName:name constantValues:values error:&error];
        CHECK(active && !error && !active.functionConstantsDictionary.count);
        CHECK(active.functionType==function.functionType && [active.name isEqual:function.name]);
        attributes(active.vertexAttributes,function.vertexAttributes);
        attributes(active.stageInputAttributes,function.stageInputAttributes);
        return function;
    };
    for (NSString *name in reference.functionNames) {
        auto f=[library newFunctionWithName:name];
        constantReflection(f,[reference newFunctionWithName:name]);
        if (f.functionConstantsDictionary.count) {
            bool required=false;
            for (MTLFunctionConstant *constant in f.functionConstantsDictionary.allValues)
                required|=constant.required;
            auto actual=[library newFunctionWithName:name constantValues:values error:nullptr];
            CHECK(bool(actual)==!required);
            if (f.functionType==MTLFunctionTypeKernel) {
                NSError *error=nil;
                CHECK(![device newComputePipelineStateWithFunction:f error:&error] &&
                      error && error.code==MTLLibraryErrorUnsupported);
            }
        }
    }
    auto p=[xMetalRenderPipelineDescriptor new];
    p.vertexFunction=[library newFunctionWithName:@"variableInputs"];
    p.fragmentFunction=[library newFunctionWithName:@"variableTexture"];
    p.colorPixelFormat=MTLPixelFormatBGRA8Unorm;
    auto layout=[MTLVertexDescriptor vertexDescriptor];
    for (NSUInteger i=0;i<2;++i) {
        layout.attributes[i].format=MTLVertexFormatFloat4;
        layout.attributes[i].offset=16*i;
    }
    layout.layouts[0].stride=32;
    p.vertexDescriptor=layout;
    NSError *error=nil;
    CHECK(![device newRenderPipelineStateWithDescriptor:p error:&error] && error &&
          error.code==MTLLibraryErrorUnsupported);

    const uint32_t zero=0, mark=221;
    CHECK(appleValue(apple,specialize(@"optionOnly"))==199);
    [values setConstantValue:&zero type:MTLDataTypeUInt atIndex:65535];
    CHECK(appleValue(apple,specialize(@"optionOnly"))==0);
    [values setConstantValue:&mark type:MTLDataTypeUInt atIndex:65535];
    CHECK(appleValue(apple,specialize(@"optionOnly"))==221);
    [values reset];
    CHECK(appleValue(apple,specialize(@"optionOnly"))==199);

    const bool off=false,on=true;
    [values setConstantValue:&off type:MTLDataTypeBool atIndex:0];
    auto single=specialize(@"variableInputs");
    CHECK(single.vertexAttributes.count==1 && single.vertexAttributes[0].active);
    [values reset];
    [values setConstantValue:&on type:MTLDataTypeBool withName:@"useTint"];
    auto all=specialize(@"variableInputs");
    CHECK(all.vertexAttributes.count==3 && all.vertexAttributes[2].active);
    CHECK([library newFunctionWithName:@"variableInputs"].vertexAttributes.count==3);

    const uint8_t strong=31, optional=2;
    alignas(4) const uint8_t pair[]={3,17}, quad[]={3,4,5,23};
    [values setConstantValue:&strong type:MTLDataTypeUChar atIndex:70];
    CHECK(appleValue(apple,specialize(@"requiredValues"))==88);
    [values setConstantValue:&optional type:MTLDataTypeUChar atIndex:7];
    [values setConstantValue:pair type:MTLDataTypeUChar2 atIndex:11];
    [values setConstantValue:quad type:MTLDataTypeUChar4 atIndex:13];
    [values setConstantValue:&off type:MTLDataTypeBool atIndex:22];
    CHECK(appleValue(apple,specialize(@"requiredValues"))==91);
    auto plain=[library newFunctionWithName:@"ordinary" constantValues:values error:&error];
    CHECK(plain && !plain.functionConstantsDictionary.count && !error);
    auto plainRef=[reference newFunctionWithName:@"ordinary" constantValues:values error:&error];
    CHECK(plainRef && !error && appleValue(apple,plainRef)==71);
    std::puts("PASS template dictionaries and conditional attributes, Apple GPU 199/0/221/199, 88/91 and 71");
}

void compare(NSString *dir,Events &events)
{
    auto path=^(NSString *sdk,NSString *name) {
        return [[dir stringByAppendingPathComponent:sdk] stringByAppendingPathComponent:name];
    };
    auto apple=MTLCreateSystemDefaultDevice();
    auto device=makeDevice(events);
    CHECK(apple && device && ![device conformsToProtocol:@protocol(MTLDevice)]);
    auto mac=reference(apple,path(@"macosx",@"matrix.metallib"));
    auto lib=load(device,path(@"iphoneos",@"matrix.metallib"));
    auto constants=reference(apple,path(@"macosx",@"constants.metallib"));
    auto special=[constants newFunctionWithName:@"optionalAdd"];
    CHECK(special && special.functionConstantsDictionary.count==1);
    auto optional=load(device,path(@"iphoneos",@"constants.metallib"));
    constantReflection([optional newFunctionWithName:@"optionalAdd"],special);
    declarations(load(device,path(@"iphoneos",@"templates.metallib")),
                 reference(apple,path(@"macosx",@"templates.metallib")));
    auto buffers=load(device,path(@"iphoneos",@"arguments.metallib"));
    auto indirect=[buffers newFunctionWithName:@"readArguments"];
    CHECK(indirect && ![indirect newArgumentEncoderWithBufferIndex:1]);
    auto arg=reference(apple,path(@"macosx",@"arguments.metallib"));
    auto arguments=[arg newFunctionWithName:@"readArguments"];
    // Exercise the deprecated reflection out-parameter with a real value
    // from a shader which actually has an argument buffer.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    MTLArgument *seed=nil;
    auto encoder=[arguments newArgumentEncoderWithBufferIndex:0 reflection:&seed];
    CHECK(encoder && seed && seed.index==0);
    MTLArgument *ours=nil;
    auto own=[indirect newArgumentEncoderWithBufferIndex:0 reflection:&ours];
    CHECK(own && ours && own.alignment==encoder.alignment && own.encodedLength==encoder.encodedLength);
    CHECK(ours.index==seed.index && ours.bufferDataSize==seed.bufferDataSize &&
          ours.bufferAlignment==seed.bufferAlignment && [ours.name isEqual:seed.name]);
    auto ptr=[ours.bufferStructType memberByName:@"values"];
    CHECK(ptr && ptr.dataType==MTLDataTypePointer && ptr.argumentIndex==4 && ptr.offset==0);
#pragma clang diagnostic pop
    CHECK(lib.functionNames.count==21 && mac.functionNames.count==21 &&
          ![lib newFunctionWithName:@""] && ![lib newFunctionWithName:@"missing"]);
    unsigned ordinary=0;
    for (NSString *name in mac.functionNames) @autoreleasepool {
        auto expected=[mac newFunctionWithName:name];
        auto actual=[lib newFunctionWithName:name];
        CHECK(expected);
        CHECK(actual && actual.device==device && expected.device==apple &&
              ![actual conformsToProtocol:@protocol(MTLFunction)]);
        CHECK(actual.functionType==expected.functionType && actual.patchType==expected.patchType &&
              actual.patchControlPointCount==expected.patchControlPointCount && actual.options==expected.options);
        CHECK([actual.name isEqualToString:expected.name] && !actual.label && !expected.label);
        CHECK(actual.functionConstantsDictionary && !actual.functionConstantsDictionary.count &&
              [actual.functionConstantsDictionary isEqualToDictionary:expected.functionConstantsDictionary]);
        attributes(actual.vertexAttributes,expected.vertexAttributes);
        attributes(actual.stageInputAttributes,expected.stageInputAttributes);
        auto mutableLabel=[NSMutableString stringWithString:name];
        actual.label=mutableLabel;
        [mutableLabel appendString:@"-edited"];
        CHECK([actual.label isEqualToString:name]);
        actual.label=nil;
        CHECK(!actual.label);
        for (NSUInteger index:{NSUInteger(0),NSUInteger(1),NSUInteger(30),NSUIntegerMax}) {
            CHECK(![actual newArgumentEncoderWithBufferIndex:index]);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            MTLArgument *out=seed;
            CHECK(![actual newArgumentEncoderWithBufferIndex:index reflection:&out] && !out);
            CHECK(![actual newArgumentEncoderWithBufferIndex:index reflection:nullptr]);
#pragma clang diagnostic pop
        }
        ++ordinary;
    }
    CHECK(ordinary==21);
    dispatch_apply(48,dispatch_get_global_queue(QOS_CLASS_DEFAULT,0),^(size_t i) {
        @autoreleasepool {
            auto f=[lib newFunctionWithName:i%2 ? @"renamedVertex":@"copyPixels"];
            CHECK(f && f.device==device);
            if (i%2) CHECK([f.vertexAttributes[1].name isEqualToString:@"surfaceTint"]);
            else CHECK(!f.stageInputAttributes && !f.vertexAttributes);
        }
    });
    std::puts("PASS 21 ordinary Apple reference functions and 1 argument buffer, 252 rejected encoder requests, 48 concurrent queries");
}

void lifetime(NSString *dir,Events &events)
{
    __weak xMetalDevice *oldDevice;
    __weak xMetalLibrary *oldLibrary;
    __weak xMetalFunction *oldFunction;
    NSArray<MTLAttribute *> *retained;
    @autoreleasepool {
        xMetalFunction *held;
        @autoreleasepool {
            auto dev=makeDevice(events);
            auto lib=load(dev,[dir stringByAppendingPathComponent:@"iphoneos/matrix.metallib"]);
            auto name=[NSMutableString stringWithString:@"renamedVertex"];
            held=[lib newFunctionWithName:name];
            [name appendString:@"-edited"];
            oldDevice=dev;
            oldLibrary=lib;
            oldFunction=held;
        }
        CHECK(oldDevice && oldLibrary && oldFunction && [held.name isEqualToString:@"renamedVertex"]);
        retained=held.stageInputAttributes;
        CHECK([retained[1].name isEqualToString:@"surfaceTint"]);
    }
    CHECK(!oldFunction && !oldLibrary && !oldDevice);
    CHECK([retained[0].name isEqualToString:@"anchor"] && retained[0].attributeType==MTLDataTypeFloat4);
    std::puts("PASS function holds its library and device, independent metadata survives release, no ownership cycle");
}
}
int main(int argc,char **argv)
{
    if (argc!=2) return 2;
    Events events{};
    @autoreleasepool {
        auto dir=[NSString stringWithUTF8String:argv[1]];
        publicMethods();
        compare(dir,events);
        lifetime(dir,events);
    }
    CHECK(events.closes==2 && !events.submissions && !events.waits && !events.abandoned);
    CHECK(events.allocations==events.frees && events.maps==events.unmaps);
    std::puts("PASS HostChannel closed twice, balanced resources, zero submissions");
}
