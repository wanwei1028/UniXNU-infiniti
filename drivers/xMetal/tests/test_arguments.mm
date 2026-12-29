// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <Metal/Metal.h>
#include <cstdio>
#include <cstdlib>
#include <cstring>

#ifdef XMETAL_APPLE_REFERENCE
static bool directLeaves;
#define CHECK(x) do { if (!(x)) { std::fprintf(stderr,"%d: %s\n",__LINE__,#x); std::abort(); } } while (0)
#else
#import "../xMetalRender.h"
#import "../xMetalResourceID.h"
#include "HostChannel.hpp"
using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
static id<MTLDevice> openDevice(Events &events)
{
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::make_unique<HostChannel>(events),session));
    return (id)[[xMetalDevice alloc] initWithSession:std::move(session)];
}
template<class F> static void rejected(F f)
{
    @try { f(); }
    @catch (NSException *ex) { CHECK([ex.name isEqual:NSInvalidArgumentException]); return; }
    CHECK(false);
}
#endif

static MTLArgumentDescriptor *field(MTLDataType t,NSUInteger i,NSUInteger n=1)
{
    auto f=[MTLArgumentDescriptor argumentDescriptor];
    f.index=i;
    f.dataType=t;
    f.arrayLength=n;
    return f;
}

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
static void verifySpecializedArguments(id<MTLLibrary> lib)
{
    auto values=[MTLFunctionConstantValues new];
    NSError *error=nil;
    for (unsigned flag=0;flag<2;++flag) {
        const bool enabled=flag!=0;
        [values setConstantValue:&enabled type:MTLDataTypeBool atIndex:26];
        auto active=[lib newFunctionWithName:@"selectBlocks" constantValues:values error:&error];
        auto shared=[lib newFunctionWithName:@"sameSlot" constantValues:values error:&error];
        CHECK(active && shared && !error && !active.functionConstantsDictionary.count);
        auto verify=[&](id<MTLFunction> f,NSUInteger slot,NSUInteger bytes) {
            MTLArgument *meta=nil;
            auto encoder=[f newArgumentEncoderWithBufferIndex:slot reflection:&meta];
            CHECK(encoder && encoder.encodedLength==bytes && encoder.alignment==8);
            CHECK(meta && meta.index==slot && meta.bufferDataSize==bytes && meta.bufferAlignment==8);
            return meta.bufferStructType;
        };
        auto field=[](MTLStructType *type,NSString *name,NSUInteger index,NSUInteger offset,
                      MTLTextureType dim,MTLBindingAccess access) {
            auto member=[type memberByName:name];
            auto ref=member.textureReferenceType;
            CHECK(member && member.dataType==MTLDataTypeTexture && member.argumentIndex==index &&
                  member.offset==offset && ref && ref.textureType==dim &&
                  ref.textureDataType==MTLDataTypeFloat && ref.access==access);
        };
        auto inputs=[&](MTLStructType *type) {
            field(type,@"source",1,0,MTLTextureType2D,MTLBindingAccessReadOnly);
            field(type,@"paired",2,8,MTLTextureType2D,MTLBindingAccessReadOnly);
            auto m=[type memberByName:@"selector"];
            CHECK(m && m.dataType==MTLDataTypeUInt && m.argumentIndex==5 && m.offset==16);
        };
        auto table=[&](MTLStructType *type) {
            field(type,@"ramp",7,0,MTLTextureType1D,MTLBindingAccessReadOnly);
            field(type,@"lut",9,8,MTLTextureType3D,MTLBindingAccessReadOnly);
        };
        inputs(verify(active,1,24));
        auto dst=verify(active,3,16);
        field(dst,@"dst",1,0,MTLTextureType2D,MTLBindingAccessWriteOnly);
        field(dst,@"copy",2,8,MTLTextureType2D,MTLBindingAccessWriteOnly);
        table(verify(active,enabled ? 6 : 8,16));
        // An unused declaration still has a layout. A disabled one does not.
        table(verify(active,9,16));
        if (enabled) inputs(verify(shared,2,24));
        else table(verify(shared,2,16));
#ifndef XMETAL_APPLE_REFERENCE
        CHECK(![active newArgumentEncoderWithBufferIndex:enabled ? 8 : 6]);
        CHECK(![active newArgumentEncoderWithBufferIndex:12]);
        CHECK(![shared newArgumentEncoderWithBufferIndex:4]);
#endif
    }
}
static void verifyNestedBuffers(id<MTLDevice> device,id<MTLLibrary> lib)
{
    auto fn=[lib newFunctionWithName:@"nestedBranches"];
    MTLArgument *binding=nil;
    auto root=[fn newArgumentEncoderWithBufferIndex:1 reflection:&binding];
    auto links=[root newArgumentEncoderForBufferAtIndex:1];
    CHECK(root.encodedLength==8 && root.alignment==8 && links.encodedLength==32 && links.alignment==8);
    auto structure=[binding.bufferStructType memberByName:@"links"].pointerType.elementStructType;
    auto children=[structure memberByName:@"children"];
    auto elems=[children.structType memberByName:@"__elems"];
    auto pointer=elems.arrayType.elementPointerType;
    CHECK(children.dataType==MTLDataTypeStruct && children.argumentIndex==3 && !children.offset &&
          elems.dataType==MTLDataTypeArray && !elems.argumentIndex && !elems.offset &&
          elems.arrayType.arrayLength==3 && !elems.arrayType.stride &&
          elems.arrayType.argumentIndexStride==1 && pointer.elementIsArgumentBuffer &&
          pointer.access==MTLBindingAccessReadOnly && pointer.dataSize==24 && pointer.alignment==8);
    CHECK([structure memberByName:@"first"].offset==24);
    auto output=[pointer.elementStructType memberByName:@"dst"].pointerType;
    CHECK(output.dataSize==16 && output.alignment==16 && output.access==MTLBindingAccessReadWrite);
    auto buf=[device newBufferWithLength:512 options:MTLResourceStorageModeShared];
    CHECK(buf && buf.contents && buf.gpuAddress);
    auto words=static_cast<uint64_t *>(buf.contents);
    memset(words,0,buf.length);
    [root setArgumentBuffer:buf offset:0];
    [root setBuffer:buf offset:32 atIndex:1];
    [links setArgumentBuffer:buf offset:32];
    id<MTLBuffer> __unsafe_unretained tables[]={buf,buf,buf};
    NSUInteger offsets[]={64,88,112};
    [links setBuffers:tables offsets:offsets withRange:NSMakeRange(3,3)];
    *static_cast<uint32_t *>([links constantDataAtIndex:6])=2;
    CHECK(words[0]==buf.gpuAddress+32 && words[7]==2);
    struct Leaf { MTLGPUAddress src,dst; uint32_t index,padding; };
    for (unsigned n=0;n<3;++n) {
        const Leaf expected={buf.gpuAddress+160+4*n,buf.gpuAddress+192+16*n,n,0};
#ifdef XMETAL_APPLE_REFERENCE
        // MTLDebugArgumentEncoder only recognizes a direct pointer when
        // requesting a child encoder. Also run the native encoder without
        // that wrapper and compare both layouts and all three GPU results.
        if (directLeaves) {
            memcpy(words+8+3*n,&expected,sizeof(Leaf));
            CHECK(words[4+n]==buf.gpuAddress+offsets[n]);
            continue;
        }
#endif
        auto leaf=[links newArgumentEncoderForBufferAtIndex:3+n];
        CHECK(leaf.encodedLength==sizeof(Leaf) && leaf.alignment==alignof(Leaf));
        [leaf setArgumentBuffer:buf startOffset:64 arrayElement:n];
        [leaf setBuffer:buf offset:160+4*n atIndex:1];
        [leaf setBuffer:buf offset:192+16*n atIndex:4];
        *static_cast<uint32_t *>([leaf constantDataAtIndex:7])=n;
        CHECK(words[4+n]==buf.gpuAddress+offsets[n] && !memcmp(words+8+3*n,&expected,sizeof(Leaf)));
#ifndef XMETAL_APPLE_REFERENCE
        rejected([&]{ [leaf setBuffer:buf offset:196 atIndex:4]; });
        rejected([&]{ [leaf setBuffer:buf offset:163 atIndex:1]; });
        CHECK(!memcmp(words+8+3*n,&expected,sizeof(Leaf)));
#endif
    }
#ifndef XMETAL_APPLE_REFERENCE
    rejected([&]{ [root setBuffer:buf offset:488 atIndex:1]; });
    rejected([&]{ [links setBuffer:buf offset:67 atIndex:3]; });
    rejected([&]{ [links setBuffer:buf offset:64 atIndex:2]; });
    rejected([&]{ [links setBuffer:buf offset:64 atIndex:6]; });
    NSUInteger bad[]={112,64,496};
    rejected([&]{ [links setBuffers:tables offsets:bad withRange:NSMakeRange(3,3)]; });
    CHECK(words[0]==buf.gpuAddress+32 && words[7]==2);
    for (unsigned n=0;n<3;++n) CHECK(words[4+n]==buf.gpuAddress+offsets[n]);
    [links setBuffer:nil offset:0 atIndex:4];
    CHECK(words[4]==buf.gpuAddress+64 && !words[5] && words[6]==buf.gpuAddress+112);
#else
    NSError *error=nil;
    auto pso=[device newComputePipelineStateWithFunction:fn error:&error];
    auto q=[device newCommandQueue];
    CHECK(q && pso && !error);
    for (unsigned n=0;n<3;++n) {
        // child n reads uint n from its own source. Verify the other
        // two leaf destinations stay untouched on every dispatch.
        words[7]=n;
        auto input=static_cast<uint32_t *>(buf.contents)+40;
        auto output=static_cast<float *>(buf.contents)+48;
        input[2*n]=101+n;
        memset(output,0,3*16);
        auto command=[q commandBuffer];
        auto compute=[command computeCommandEncoder];
        [compute setComputePipelineState:pso];
        [compute setBuffer:buf offset:0 atIndex:1];
        [compute useResource:buf usage:MTLResourceUsageRead|MTLResourceUsageWrite];
        [compute dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(1,1,1)];
        [compute endEncoding];
        [command commit];
        [command waitUntilCompleted];
        CHECK(!command.error);
        for (unsigned j=0;j<12;++j) CHECK(output[j]==(j/4==n ? float(101+n) : 0.0f));
    }
    std::printf("PASS Apple GPU three dynamic nested leaves, %s\n",directLeaves ? "C layout" : "child encoders");
#endif
    std::puts("PASS three nested argument levels, sparse IDs, array of three pointers and C ABI byte layout");
}
#pragma clang diagnostic pop

#ifndef XMETAL_APPLE_REFERENCE
static void verifyArgumentAccess(id<MTLDevice> device, id<MTLBuffer> buf, id<MTLTexture> input,
                                 id<MTLSamplerState> sampler)
{
    auto d=(xMetalDevice *)device;
    NSSet *buffers=[NSSet setWithObject:buf];
    NSUInteger offset=NSUIntegerMax;
    auto resolve=[&](MTLGPUAddress addr,NSUInteger bytes,NSUInteger alignment,NSSet *in,NSSet *out,bool r,bool w) {
        return (id)xMetalResolveArgumentAddress(d,addr,bytes,alignment,in,out,r,w,&offset);
    };
    const auto address=buf.gpuAddress+buf.length-16;
    CHECK(resolve(address,16,16,buffers,nil,true,false)==buf && offset==buf.length-16);
    CHECK(resolve(address,16,16,nil,buffers,false,true)==buf && offset==buf.length-16);
    CHECK(resolve(address,16,16,buffers,buffers,true,true)==buf && offset==buf.length-16);
    CHECK(!resolve(address,16,16,nil,buffers,true,true) && !offset);
    CHECK(!resolve(address,16,16,buffers,nil,false,true));
    CHECK(!resolve(address,16,16,buffers,buffers,false,false));
    CHECK(!resolve(address,17,16,buffers,nil,true,false));
    CHECK(!resolve(address+1,4,4,buffers,nil,true,false));
    CHECK(!resolve(address,4,3,buffers,nil,true,false));
    CHECK(!resolve(address,0,1,buffers,nil,true,false));
    CHECK(!resolve(UINT64_MAX-7,16,8,buffers,nil,true,false));
    Events more;
    @autoreleasepool {
        auto foreign=openDevice(more);
        CHECK(!xMetalResolveArgumentAddress((xMetalDevice *)foreign,address,16,16,buffers,nil,true,false,&offset));
        auto other=[foreign newBufferWithLength:buf.length options:0];
        CHECK(other && !resolve(address,16,16,[NSSet setWithObject:other],nil,true,false));
    }
    __weak id<MTLBuffer> weak=nil;
    MTLGPUAddress old=0;
    @autoreleasepool {
        auto temp=[device newBufferWithLength:32 options:0];
        weak=temp;
        old=temp.gpuAddress;
        CHECK(old && resolve(old,32,8,[NSSet setWithObject:temp],nil,true,false)==temp);
    }
    CHECK(!weak && !resolve(old,32,8,buffers,nil,true,false));
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                              width:16 height:16 mipmapped:NO];
    td.storageMode=MTLStorageModeShared;
    td.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite;
    td.allowGPUOptimizedContents=NO;
    auto out=[device newTextureWithDescriptor:td];
    CHECK(out);
    NSSet *textures=[NSSet setWithObjects:input,out,sampler,nil];
    CHECK((id)xMetalResolveArgumentTexture(d,input.gpuResourceID,textures,nil,true,false)==input);
    CHECK(!xMetalResolveArgumentTexture(d,input.gpuResourceID,nil,textures,false,true));
    CHECK(!xMetalResolveArgumentTexture(d,out.gpuResourceID,textures,nil,true,true));
    CHECK(!xMetalResolveArgumentTexture(d,out.gpuResourceID,nil,textures,true,true));
    CHECK(!xMetalResolveArgumentTexture(d,out.gpuResourceID,textures,textures,false,false));
    CHECK(!xMetalResolveArgumentTexture(d,sampler.gpuResourceID,textures,nil,true,false));
    CHECK((id)xMetalResolveArgumentTexture(d,out.gpuResourceID,nil,textures,false,true)==out);
    CHECK((id)xMetalResolveArgumentTexture(d,out.gpuResourceID,textures,textures,true,true)==out);
    std::puts("PASS GPU address bounds, device isolation, weak lifetime, read and write declarations");
}
#endif

static void verifyArguments(id<MTLDevice> d,NSString *path)
{
#if !defined(XMETAL_APPLE_REFERENCE)
    CHECK(d.argumentBuffersSupport==MTLArgumentBuffersTier1);
#endif
    NSError *error=nil;
    auto lib=[d newLibraryWithURL:[NSURL fileURLWithPath:[path stringByAppendingPathComponent:@"args.metallib"]] error:&error];
    CHECK(lib && !error);
    verifySpecializedArguments(lib);
    verifyNestedBuffers(d,lib);
    auto fn=[lib newFunctionWithName:@"go"];
    CHECK(fn);
    auto enc=[fn newArgumentEncoderWithBufferIndex:2];
    CHECK(enc && enc.device==d && enc.encodedLength==80 && enc.alignment==16);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    MTLArgument *binding=nil;
    CHECK([fn newArgumentEncoderWithBufferIndex:2 reflection:&binding] && binding);
    auto tex=[binding.bufferStructType memberByName:@"tex"];
    auto ref=tex.arrayType.elementTextureReferenceType;
    CHECK(tex.argumentIndex==4 && tex.offset==8 && tex.arrayType.arrayLength==2 && !tex.arrayType.stride &&
          tex.arrayType.argumentIndexStride==1);
    CHECK(ref && !ref.isDepthTexture && ref.textureType==MTLTextureType2D &&
          ref.textureDataType==MTLDataTypeFloat && ref.access==MTLBindingAccessReadOnly);
#pragma clang diagnostic pop
    auto nested=[enc newArgumentEncoderForBufferAtIndex:12];
    CHECK(nested && nested.encodedLength==8 && nested.alignment==8);
    auto buf=[d newBufferWithLength:1024 options:MTLResourceStorageModeShared];
    auto src=[d newBufferWithLength:512 options:MTLResourceStorageModeShared];
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                              width:16 height:16 mipmapped:NO];
    td.storageMode=MTLStorageModeShared;
    td.usage=MTLTextureUsageShaderRead;
    td.allowGPUOptimizedContents=NO;
    auto a=[d newTextureWithDescriptor:td], b=[d newTextureWithDescriptor:td];
    auto sd=[MTLSamplerDescriptor new];
    sd.supportArgumentBuffers=YES;
    auto sampler=[d newSamplerStateWithDescriptor:sd];
    CHECK(buf && src);
    CHECK(a && b);
    CHECK(sampler);
    std::memset(buf.contents,0,buf.length);
    [nested setArgumentBuffer:buf offset:512];
    [nested setBuffer:src offset:64 atIndex:1];
    [enc setArgumentBuffer:buf startOffset:0 arrayElement:1];
    [enc setBuffer:src offset:32 atIndex:2];
    id<MTLTexture> __unsafe_unretained textures[]={a,b};
    [enc setTextures:textures withRange:NSMakeRange(4,2)];
    [enc setSamplerState:sampler atIndex:6];
    [enc setBuffer:buf offset:512 atIndex:12];
    auto bytes=static_cast<uint8_t *>(buf.contents)+80;
    CHECK([enc constantDataAtIndex:9]==bytes+32 && [enc constantDataAtIndex:11]==bytes+48);
    auto words=reinterpret_cast<uint64_t *>(bytes);
    CHECK(words[0]==src.gpuAddress+32 && words[1]==a.gpuResourceID._impl && words[2]==b.gpuResourceID._impl);
    CHECK(words[3]==sampler.gpuResourceID._impl && words[8]==buf.gpuAddress+512);
    CHECK(static_cast<uint64_t *>(buf.contents)[64]==src.gpuAddress+64);
    auto ptr=field(MTLDataTypePointer,2,2), vec=field(MTLDataTypeFloat3,8);
    auto val=field(MTLDataTypeInt,20,2), smp=field(MTLDataTypeSampler,26);
    auto e=[d newArgumentEncoderWithArguments:@[ptr,vec,val,smp]];
    CHECK(e && e.encodedLength==48 && e.alignment==16);
    [e setArgumentBuffer:buf offset:0];
    auto base=static_cast<uint8_t *>(buf.contents);
    CHECK([e constantDataAtIndex:8]==base+16 && [e constantDataAtIndex:21]==base+36);
    id<MTLBuffer> __unsafe_unretained sources[]={src,buf};
    NSUInteger offsets[]={16,256};
    [e setBuffers:sources offsets:offsets withRange:NSMakeRange(2,2)];
    auto data=static_cast<uint64_t *>(buf.contents);
    CHECK(data[0]==src.gpuAddress+16 && data[1]==buf.gpuAddress+256);
#ifdef XMETAL_APPLE_REFERENCE
    auto add=[lib newFunctionWithName:@"addIndirect"];
    auto indirect=[add newArgumentEncoderWithBufferIndex:0];
    auto pso=[d newComputePipelineStateWithFunction:add error:&error];
    auto dst=[d newBufferWithLength:288 options:MTLResourceStorageModeShared];
    CHECK(pso && !error && indirect.encodedLength==16 && dst);
    [indirect setArgumentBuffer:buf offset:256];
    for (unsigned i=0;i<64;++i) static_cast<uint32_t *>(src.contents)[4+i]=i*17;
    auto queue=[d newCommandQueue];
    auto cmd=[queue commandBuffer];
    auto compute=[cmd computeCommandEncoder];
    [compute setComputePipelineState:pso];
    [compute setBuffer:buf offset:256 atIndex:0];
    [compute setBuffer:dst offset:16 atIndex:1];
    [compute useResource:src usage:MTLResourceUsageRead];
    [compute dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
    [compute endEncoding];
    [indirect setBuffer:src offset:16 atIndex:4];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(!cmd.error);
    for (unsigned i=0;i<64;++i) CHECK(static_cast<uint32_t *>(dst.contents)[4+i]==i*17+3);
    std::puts("PASS Apple GPU argument buffer dispatch, 64 outputs from late-bound read pointer");
#else
    verifyArgumentAccess(d,src,a,sampler);
    CHECK((![d newArgumentEncoderWithArguments:@[ptr,field(MTLDataTypeInt,3)]]));
    CHECK(![d newArgumentEncoderWithArguments:@[field(MTLDataTypePointer,NSUIntegerMax,2)]]);
    CHECK(xMetalResolveResourceID((xMetalDevice *)d,a.gpuResourceID)==a);
    Events more;
    @autoreleasepool {
        auto other=openDevice(more);
        CHECK(!xMetalResolveResourceID((xMetalDevice *)other,a.gpuResourceID));
        auto foreign=[other newTextureWithDescriptor:td];
        textures[0]=b; textures[1]=foreign;
        rejected([&]{ [enc setTextures:textures withRange:NSMakeRange(4,2)]; });
        CHECK(words[1]==a.gpuResourceID._impl && words[2]==b.gpuResourceID._impl);
    }
    MTLResourceID old{};
    @autoreleasepool {
        auto temp=[d newTextureWithDescriptor:td];
        old=temp.gpuResourceID;
        CHECK(old._impl && xMetalResolveResourceID((xMetalDevice *)d,old)==temp);
    }
    CHECK(!xMetalResolveResourceID((xMetalDevice *)d,old));
    rejected([&]{ [enc setArgumentBuffer:buf offset:1024]; });
    rejected([&]{ [enc setBuffer:src offset:512 atIndex:2]; });
    rejected([&]{ [enc constantDataAtIndex:10]; });
    [enc setArgumentBuffer:nil offset:0];
    rejected([&]{ [enc constantDataAtIndex:9]; });
#endif
}

int main(int argc,char **argv)
{
#ifdef XMETAL_APPLE_REFERENCE
    directLeaves=argc==3 && !std::strcmp(argv[2],"--direct-leaves");
    CHECK(argc==2 || directLeaves);
#else
    CHECK(argc==2);
    Events events;
#endif
    @autoreleasepool {
#ifdef XMETAL_APPLE_REFERENCE
        auto d=MTLCreateSystemDefaultDevice();
#else
        auto d=openDevice(events);
#endif
        verifyArguments(d,[NSString stringWithUTF8String:argv[1]]);
    }
    std::puts("PASS argument buffers: AIR, nested pointers, texture array, sampler, constants and descriptor layout");
}
