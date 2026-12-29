// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <Metal/Metal.h>
#include <array>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <initializer_list>

#if XMETAL_APPLE_REFERENCE
#define CHECK(x) do { if (!(x)) { std::fprintf(stderr,"%d: %s\n",__LINE__,#x); std::abort(); } } while (0)
using Device = id<MTLDevice>;
#else
#import "../xMetal.h"
#import "../xMetal4.h"
#include "HostChannel.hpp"
using namespace xmetal::driver;
using namespace xmetal::driver::test;
using Device = xMetalDevice *;
@interface xMetalDevice (TensorTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
#endif

namespace {
MTLTensorExtents *shape(std::initializer_list<NSInteger> values)
{
    return [[MTLTensorExtents alloc] initWithRank:values.size() values:values.begin()];
}

void reference(Device device)
{
    NSError *error=nil;
    auto d=[MTLTensorDescriptor new];
    d.dimensions=shape({6,4,2});
    d.strides=shape({1,8,40});
    auto plan=[device tensorSizeAndAlignWithDescriptor:d];
    CHECK(plan.size==320 && plan.align==4);
    auto src=[device newBufferWithLength:512 options:0];
    auto dst=[device newBufferWithLength:512 options:0];
    auto a=[src newTensorWithDescriptor:d offset:16 error:&error];
    CHECK(a && !error && a.buffer==(id)src && a.bufferOffset==16 && a.dataType==MTLTensorDataTypeFloat32);
    CHECK([a.strides extentAtDimensionIndex:2]==40 && a.allocatedSize==src.allocatedSize);
    d.dimensions=shape({3,4});
    d.strides=nil;
    auto b=[device newTensorWithDescriptor:d error:&error];
    CHECK(b && !error && !b.buffer && !b.bufferOffset && !b.strides && a.dimensions.rank==3);
    d.dimensions=shape({8,6});
    d.strides=shape({1,10});
    auto attachment=[MTLTensorBufferAttachments new];
    [attachment setBuffer:(id)dst offset:32 forPlane:MTLTensorPlaneTypeData];
    auto c=[device newTensorWithDescriptor:d attachments:attachment error:&error];
    [attachment reset];
    CHECK(c && !error && c.buffer==(id)dst && c.bufferOffset==32 && !c.auxiliaryPlanes.count);
    std::memset(src.contents,0x55,512);
    std::memset(dst.contents,0x33,512);
    std::array<float,32> input{},output{};
    for (unsigned i=0;i<12;++i) input[(i/4)*7+i%4]=float(i+1);
    auto origin=shape({1,1,1}),extent=shape({4,3,1});
    [a replaceSliceOrigin:origin sliceDimensions:extent withBytes:input.data() strides:shape({1,7,21})];
    auto p=static_cast<float *>(src.contents);
    for (unsigned i=0;i<12;++i) CHECK(p[4+40+9+(i/4)*8+i%4]==float(i+1));
    auto queue=[device newCommandQueue];
    auto cmd=[queue commandBuffer];
    auto enc=[cmd blitCommandEncoder];
    auto zero=shape({0,0}),to=shape({2,2});
    [enc copyFromTensor:a sourceOrigin:origin sourceDimensions:extent toTensor:b
       destinationOrigin:zero destinationDimensions:b.dimensions];
    [enc copyFromTensor:b sourceOrigin:zero sourceDimensions:b.dimensions sourcePlane:MTLTensorPlaneTypeData
                toTensor:c destinationOrigin:to destinationDimensions:shape({4,3}) destinationPlane:MTLTensorPlaneTypeData];
    [enc endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(cmd.status==MTLCommandBufferStatusCompleted && !cmd.error);
    [c getBytes:output.data() strides:shape({1,7}) fromSliceOrigin:to sliceDimensions:shape({4,3})
     plane:MTLTensorPlaneTypeData];
    CHECK(output==input);
    auto bytes=static_cast<uint8_t *>(dst.contents);
    for (unsigned i=0;i<512;++i) {
        auto index=i/4;
        if (index<30 || index>=54 || (index-30)%10>=4) CHECK(bytes[i]==0x33);
    }
    std::puts("PASS tensor stride, offset, two reshape blits and padding");

    auto set=[(id<MTLDevice>)device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
    CHECK(set && !error);
    [set addAllocation:a];
    [set addAllocation:b];
    [set addAllocation:c];
    [set commit];
    CHECK(set.allocationCount==3 && [set containsAllocation:b]);
#if !XMETAL_APPLE_REFERENCE
    const auto footprint=set.allocatedSize;
    CHECK(footprint==src.allocatedSize+b.allocatedSize+dst.allocatedSize);
    [set addAllocation:(id)src];
    [set addAllocation:(id)dst];
    [set commit];
    CHECK(set.allocationCount==5 && set.allocatedSize==footprint);
    [set removeAllocation:(id)src];
    [set removeAllocation:(id)dst];
    [set commit];
#endif
    auto q=[device newMTL4CommandQueue];
    auto allocator=[device newCommandAllocator];
    auto buffer=[device newCommandBuffer];
    [buffer beginCommandBufferWithAllocator:allocator];
    [buffer useResidencySet:set];
    auto compute=[buffer computeCommandEncoder];
    for (unsigned i=0;i<12;++i) input[(i/4)*7+i%4]=float(32-i);
    [a replaceSliceOrigin:origin sliceDimensions:extent withBytes:input.data() strides:shape({1,7,21})];
    [compute copyFromTensor:a sourceOrigin:origin sourceDimensions:extent toTensor:b
           destinationOrigin:zero destinationDimensions:b.dimensions];
    [compute barrierAfterEncoderStages:MTLStageBlit beforeEncoderStages:MTLStageBlit
                    visibilityOptions:MTL4VisibilityOptionDevice];
    [compute copyFromTensor:b sourceOrigin:zero sourceDimensions:b.dimensions sourcePlane:MTLTensorPlaneTypeData
                   toTensor:c destinationOrigin:to destinationDimensions:shape({4,3}) destinationPlane:MTLTensorPlaneTypeData];
    CHECK(compute.stages==MTLStageBlit);
    [compute endEncoding];
    [buffer endCommandBuffer];
    auto done=dispatch_semaphore_create(0);
    auto options=[MTL4CommitOptions new];
    [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
        CHECK(!feedback.error);
        dispatch_semaphore_signal(done);
    }];
    __unsafe_unretained id<MTL4CommandBuffer> commands[]={buffer};
    [q commit:commands count:1 options:options];
    CHECK(!dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,5*NSEC_PER_SEC)));
    [allocator reset];
    [c getBytes:output.data() strides:shape({1,7}) fromSliceOrigin:to sliceDimensions:shape({4,3})];
    CHECK(output==input);
    for (unsigned i=0;i<512;++i) {
        auto index=i/4;
        if (index<30 || index>=54 || (index-30)%10>=4) CHECK(bytes[i]==0x33);
    }
    std::puts("PASS Metal 4 tensor residency, strided and standalone tensor copies with a blit barrier and padding");
}

void packedStrides(Device device)
{
    auto buffer=[device newBufferWithLength:512 options:0];
    auto d=[MTLTensorDescriptor new];
    d.dimensions=shape({32,3});
    auto origin=shape({8,1}),size=shape({8,2});
    for (auto type:{MTLTensorDataTypeUInt2,MTLTensorDataTypeUInt4}) {
        const unsigned bits=type==MTLTensorDataTypeUInt2 ? 2 : 4;
        d.dataType=type;
        d.strides=shape({1,1024/bits});
        auto t=[buffer newTensorWithDescriptor:d offset:128 error:nullptr];
        CHECK(t);
        std::array<uint8_t,512> expected;
        std::array<uint8_t,32> input,output,readback;
        expected.fill(0xcc);
        std::memset(buffer.contents,0xcc,buffer.length);
        for (unsigned i=0;i<input.size();++i) input[i]=uint8_t(0x31+i);
        output.fill(0xaa);
        readback.fill(0xaa);
        // A slice of eight elements occupies `bits` packed bytes per row.
        for (unsigned y=0;y<2;++y) for (unsigned x=0;x<bits;++x) {
            const auto value=input[y*3*bits+2*x];
            expected[256+y*128+bits+x]=value;
            readback[y*4*bits+3*x]=value;
        }
        [t replaceSliceOrigin:origin sliceDimensions:size withBytes:input.data() strides:shape({2,24})];
        CHECK(!std::memcmp(buffer.contents,expected.data(),expected.size()));
        [t getBytes:output.data() strides:shape({3,32}) fromSliceOrigin:origin sliceDimensions:size
              plane:MTLTensorPlaneTypeData];
        CHECK(output==readback);
    }
    std::puts("PASS tensor packed 2/4-bit slices with independent CPU strides and guards");
}

void sharedSlices(Device device)
{
    auto d=[MTLTensorDescriptor new];
    d.dimensions=shape({8,3});
    d.strides=shape({1,10});
    std::array<float,40> expected;
    for (unsigned i=0;i<expected.size();++i) expected[i]=float(i+1);
    auto buffer=[device newBufferWithLength:sizeof(expected) options:0];
    std::memcpy(buffer.contents,expected.data(),sizeof(expected));
    auto t=[buffer newTensorWithDescriptor:d offset:16 error:nullptr];
    CHECK(t);
    auto p=static_cast<float *>(buffer.contents)+4;
    auto left=shape({0,0}),right=shape({6,0}),size=shape({2,3});
    [t replaceSliceOrigin:left sliceDimensions:size withBytes:p+2 strides:d.strides];
    [t getBytes:p+4 strides:d.strides fromSliceOrigin:right sliceDimensions:size];
    for (unsigned i:{4u,14u,24u}) for (unsigned j:{i,i+1}) {
        expected[j]=expected[j+2];
        expected[j+4]=expected[j+6];
    }
    CHECK(!std::memcmp(buffer.contents,expected.data(),sizeof(expected)));
    auto queue=[device newCommandQueue];
    auto cmd=[queue commandBuffer];
    auto enc=[cmd blitCommandEncoder];
    [enc copyFromTensor:t sourceOrigin:left sourceDimensions:size toTensor:t
      destinationOrigin:right destinationDimensions:size];
    [enc endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(cmd.status==MTLCommandBufferStatusCompleted && !cmd.error);
    for (unsigned i:{4u,14u,24u}) for (unsigned j:{i,i+1}) expected[j+6]=expected[j];
    CHECK(!std::memcmp(buffer.contents,expected.data(),sizeof(expected)));
    std::puts("PASS tensor disjoint columns in one buffer for CPU reads, writes and blits");
}

void scalar(Device device)
{
    auto d=[MTLTensorDescriptor new];
    d.dimensions=shape({});
    d.strides=shape({});
    auto plan=[device tensorSizeAndAlignWithDescriptor:d];
    CHECK(plan.size==4 && plan.align==4);
    auto buffer=[device newBufferWithLength:8 options:0];
    auto t=[buffer newTensorWithDescriptor:d offset:4 error:nullptr];
    CHECK(t && t.buffer==(id)buffer && !t.dimensions.rank && !t.strides);
    std::puts("PASS tensor scalar buffer metadata");
}

#if !XMETAL_APPLE_REFERENCE
void formats(Device device)
{
    auto d=[MTLTensorDescriptor new];
    auto buffer=[device newBufferWithLength:2048 options:0];
    auto origin=shape({0,0});
    d.dimensions=shape({32,2});
    std::array<uint8_t,256> input{},output{};
    for (unsigned i=0;i<input.size();++i) input[i]=uint8_t(i+1);
    struct Data { MTLTensorDataType type; unsigned bits; };
    const Data types[]={{MTLTensorDataTypeFloat32,32},{MTLTensorDataTypeInt32,32},{MTLTensorDataTypeUInt32,32},
        {MTLTensorDataTypeFloat16,16},{MTLTensorDataTypeBFloat16,16},{MTLTensorDataTypeUInt16,16},
        {MTLTensorDataTypeInt16,16},{MTLTensorDataTypeInt8,8},{MTLTensorDataTypeUInt8,8},
        {MTLTensorDataTypeMetalFloat8E4M3,8},{MTLTensorDataTypeMetalFloat8E5M2,8},
        {MTLTensorDataTypeUInt4,4},{MTLTensorDataTypeInt4,4},{MTLTensorDataTypeMetalFloat4E2M1,4},
        {MTLTensorDataTypeUInt2,2},{MTLTensorDataTypeInt2,2}};
    for (auto [type,bits]:types) {
        d.dataType=type;
        d.strides=shape({1,1024/bits});
        auto size=[device tensorSizeAndAlignWithDescriptor:d];
        CHECK(size.size==256 && size.align && !(128%size.align));
        auto a=[buffer newTensorWithDescriptor:d offset:128 error:nullptr];
        CHECK(a);
        std::memset(buffer.contents,0xfc,buffer.length);
        [a replaceSliceOrigin:origin sliceDimensions:d.dimensions plane:MTLTensorPlaneTypeData
                    withBytes:input.data() strides:shape({1,32})];
        output.fill(0);
        [a getBytes:output.data() strides:shape({1,32}) fromSliceOrigin:origin sliceDimensions:d.dimensions];
        const unsigned row=4*bits;
        CHECK(!std::memcmp(input.data(),output.data(),2*row));
        const auto p=static_cast<uint8_t *>(buffer.contents);
        for (unsigned i=0;i<buffer.length;++i) {
            const bool live=i>=128 && i<384 && i%128<row;
            CHECK(p[i]==(live ? input[(i/128-1)*row+i%128] : 0xfc));
        }
    }
    d.dataType=MTLTensorDataTypeFloat32;
    d.strides=nil;
    for (auto axes:{shape({}),shape({1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1})}) {
        d.dimensions=axes;
        auto a=[device newTensorWithDescriptor:d error:nullptr];
        CHECK(a && a.dimensions.rank==axes.rank);
        NSInteger zeros[MTL_TENSOR_MAX_RANK]{};
        auto start=[[MTLTensorExtents alloc] initWithRank:axes.rank values:zeros];
        float value=121.5f,result=0.f;
        [a replaceSliceOrigin:start sliceDimensions:axes withBytes:&value strides:axes];
        [a getBytes:&result strides:axes fromSliceOrigin:start sliceDimensions:axes];
        CHECK(result==value);
    }
    std::puts("PASS tensor 16 data formats, scalar and rank 16");
}

void rejected(Device device)
{
    auto buf=[device newBufferWithLength:256 options:0];
    NSError *error=nil;
    for (unsigned i=0;i<14;++i) {
        auto d=[MTLTensorDescriptor new];
        d.dimensions=shape({4,4});
        d.strides=shape({1,4});
        NSUInteger offset=0;
        switch (i) {
        case 0: d.dimensions=shape({4,0}); break;
        case 1: d.strides=shape({2,8}); break;
        case 2: d.strides=shape({1,3}); break;
        case 3: d.strides=shape({1,NSIntegerMax}); break;
        case 4: d.strides=shape({1}); break;
        case 5: d.storageMode=MTLStorageModePrivate; break;
        case 6: d.usage=MTLTensorUsageMachineLearning; d.dataType=MTLTensorDataTypeInt32; break;
        case 7: d.dataType=MTLTensorDataTypeMetalFloat8UE8M0; break;
        case 8: d.auxiliaryPlanes=[MTLTensorAuxiliaryPlaneDescriptorMap new]; break;
        case 9: d.dataType=MTLTensorDataTypeUInt4; break;
        case 10: offset=2; break;
        case 11: offset=196; break;
        case 12: offset=NSUIntegerMax-3; break;
        case 13: d.strides=nil; break;
        }
        CHECK(![buf newTensorWithDescriptor:d offset:offset error:&error]);
        CHECK([error.domain isEqualToString:MTLTensorDomain] && error.code==MTLTensorErrorInvalidDescriptor);
    }
    auto d=[MTLTensorDescriptor new];
    d.dimensions=shape({4,4});
    d.strides=shape({1,4});
    CHECK(![device newTensorWithDescriptor:d error:&error]);
    auto t=[buf newTensorWithDescriptor:d offset:0 error:&error];
    CHECK(t && !error);
    d.strides=nil;
    const auto plan=[device tensorSizeAndAlignWithDescriptor:d];
    CHECK(!plan.size && !plan.align);
    auto attachments=[MTLTensorBufferAttachments new];
    [attachments setBuffer:(id)buf offset:0 forPlane:MTLTensorPlaneTypeData];
    CHECK(![device newTensorWithDescriptor:d attachments:attachments error:&error]);
    CHECK([error.domain isEqualToString:MTLTensorDomain] && error.code==MTLTensorErrorInvalidDescriptor);
    auto s=[device newTensorWithDescriptor:d error:&error];
    CHECK(s && !error);
    auto origin=shape({0,0});
    auto q=[device newCommandQueue];
    for (unsigned i=0;i<5;++i) {
        auto cmd=[q commandBuffer];
        auto enc=[cmd blitCommandEncoder];
        [enc copyFromTensor:s sourceOrigin:origin sourceDimensions:d.dimensions toTensor:t
          destinationOrigin:origin destinationDimensions:d.dimensions];
        if (i==4) {
            auto size=shape({2,2});
            [enc copyFromTensor:t sourceOrigin:origin sourceDimensions:size toTensor:t
              destinationOrigin:shape({0,1}) destinationDimensions:size];
        } else [enc copyFromTensor:s sourceOrigin:origin sourceDimensions:d.dimensions
                sourcePlane:(i==0 ? MTLTensorPlaneTypeScales : MTLTensorPlaneTypeData)
                   toTensor:(i==1 ? s : t) destinationOrigin:(i==2 ? shape({1,0}) : origin)
      destinationDimensions:(i==3 ? shape({2,4}) : d.dimensions) destinationPlane:MTLTensorPlaneTypeData];
        [enc endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(cmd.status==MTLCommandBufferStatusError && cmd.error && !cmd.submittedFence);
    }
    std::array<float,16> bytes{};
    bool rejected=false;
    @try { [t getBytes:bytes.data() strides:shape({1,3}) fromSliceOrigin:origin sliceDimensions:d.dimensions]; }
    @catch (NSException *e) { rejected=[e.name isEqualToString:NSInvalidArgumentException]; }
    CHECK(rejected);
    std::memset(buf.contents,0x55,buf.length);
    auto p=static_cast<float *>(buf.contents);
    p[0]=33.f;
    rejected=false;
    @try { [t getBytes:p+4 strides:t.strides fromSliceOrigin:origin sliceDimensions:shape({2,2})]; }
    @catch (NSException *e) { rejected=[e.name isEqualToString:NSInvalidArgumentException]; }
    CHECK(rejected && p[4]!=p[0]);
    std::puts("PASS invalid tensor descriptors, CPU strides, overlap and 5 rejected blits without partial submission");
}
#endif
}

int main()
{
#if !XMETAL_APPLE_REFERENCE
    Events events;
#endif
    @autoreleasepool {
#if XMETAL_APPLE_REFERENCE
        auto d=MTLCreateSystemDefaultDevice();
#else
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::make_unique<HostChannel>(events),session));
        auto d=[[xMetalDevice alloc] initWithSession:session];
#endif
        reference(d);
        packedStrides(d);
        sharedSlices(d);
        scalar(d);
#if !XMETAL_APPLE_REFERENCE
        formats(d);
        rejected(d);
        CHECK(events.submissions==4 && events.waits==4); // Two legacy submissions and two Metal 4 blit stages.
#endif
    }
}
