// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../RecordedWork.hpp"
#include "../NativeAdrenoFlexABI.hpp"
#import "../xMetalResourceID.h"
#include "HostChannel.hpp"
#include <unistd.h>
using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (AccelerationTests)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

namespace {
struct StorageChannel final : Channel {
    HostChannel host;
    uint64_t imported=0,next=UINT64_C(1)<<32;
    explicit StorageChannel(Events &e):host(e) { host.params.flags|=NativeAdrenoParamsImportRwCoherent; }
    IOReturn map(uint32_t t,void **a,uint64_t *n) override { return host.map(t,a,n); }
    IOReturn unmap(uint32_t t,void *a) override { return host.unmap(t,a); }
    IOReturn close() override { CHECK(!imported); return host.close(); }
    IOReturn call(uint32_t m,const void *in,size_t n,void *out,size_t size) override {
        if (m==NativeAdrenoMethodBoImport) {
            auto &q=*static_cast<const NativeAdrenoAbiBoImport *>(in);
            CHECK(!imported && q.address && !(q.address%getpagesize()) && q.bytes==2u*getpagesize());
            imported=++next;
            *static_cast<NativeAdrenoAbiBoAllocReply *>(out)={imported};
            return kIOReturnSuccess;
        }
        if (m==NativeAdrenoMethodBoMap) {
            auto &q=*static_cast<const NativeAdrenoAbiBoMap *>(in);
            if (q.handle==imported) {
                CHECK(q.iova && q.permissions==3 && q.reserved==xmetal::driver::abi::MapRequireWritableCoherentImport);
                *static_cast<NativeAdrenoAbiBoMapReply *>(out)={q.iova};
                return kIOReturnSuccess;
            }
        }
        if (m==NativeAdrenoMethodBoFree && static_cast<const NativeAdrenoAbiBoFree *>(in)->handle==imported) {
            imported=0;
            return kIOReturnSuccess;
        }
        return host.call(m,in,n,out,size);
    }
};
id<MTLDevice> open(Events &e)
{
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::make_unique<StorageChannel>(e),session));
    return (id)[[xMetalDevice alloc] initWithSession:std::move(session)];
}
void verify(id<MTLDevice> device,id<MTLDevice> other)
{
    CHECK(!device.supportsRaytracing && !device.supportsRaytracingFromRender);
    CHECK(![device newAccelerationStructureWithSize:0] && ![device newAccelerationStructureWithSize:NSUIntegerMax]);
    CHECK(![device heapAccelerationStructureSizeAndAlignWithSize:0].size);
    CHECK(![device heapAccelerationStructureSizeAndAlignWithSize:NSUIntegerMax].size);
    MTLResourceID token{};
    @autoreleasepool {
        auto a=[device newAccelerationStructureWithSize:4097];
        CHECK(a.size==4097 && a.allocatedSize==8192 && device.currentAllocatedSize==a.allocatedSize);
        CHECK(a.storageMode==MTLStorageModePrivate && a.hazardTrackingMode==MTLHazardTrackingModeTracked && !a.heap);
        CHECK([(id)a backing]->gpuAddress() && ![(id)a backing]->contents());
        token=a.gpuResourceID;
        CHECK(token._impl && token._impl==a.gpuResourceID._impl);
        CHECK(xMetalResolveResourceID((id)device,token)==a && !xMetalResolveResourceID((id)other,token));
        auto p=[MTLArgumentDescriptor argumentDescriptor], t=[MTLArgumentDescriptor argumentDescriptor];
        p.dataType=MTLDataTypePrimitiveAccelerationStructure;
        t.dataType=MTLDataTypeInstanceAccelerationStructure;
        p.index=0; t.index=1;
        auto args=[device newArgumentEncoderWithArguments:@[p,t]];
        CHECK(args.encodedLength==16);
        auto b=[device newBufferWithLength:args.encodedLength options:MTLResourceStorageModeShared];
        [args setArgumentBuffer:b offset:0];
        [args setAccelerationStructure:a atIndex:0];
        [args setAccelerationStructure:a atIndex:1];
        auto values=static_cast<uint64_t *>(b.contents);
        CHECK(values[0]==token._impl && values[1]==token._impl);
        [args setAccelerationStructure:nil atIndex:0];
        CHECK(!values[0] && values[1]==token._impl);
        BOOL rejected=NO;
        @try { [args setAccelerationStructure:[other newAccelerationStructureWithSize:4096] atIndex:1]; }
        @catch (NSException *ex) { rejected=[ex.name isEqual:NSInvalidArgumentException]; }
        CHECK(rejected && values[1]==token._impl);
    }
    CHECK(!device.currentAllocatedSize && !xMetalResolveResourceID((id)device,token));
    const auto page=NSUInteger(getpagesize()), length=page+13;
    const auto plan=[device heapAccelerationStructureSizeAndAlignWithSize:length];
    CHECK(plan.align==page && plan.size==2*page);
    for (auto type:{MTLHeapTypeAutomatic,MTLHeapTypePlacement}) @autoreleasepool {
        auto hd=[MTLHeapDescriptor new];
        hd.storageMode=MTLStorageModeShared;
        hd.hazardTrackingMode=MTLHazardTrackingModeTracked;
        hd.size=4*page;
        hd.type=type;
        auto heap=[device newHeapWithDescriptor:hd];
        CHECK(heap && !heap.usedSize);
        const bool placed=type==MTLHeapTypePlacement;
        auto a=placed ? [heap newAccelerationStructureWithSize:length offset:page] : [heap newAccelerationStructureWithSize:length];
        CHECK(a && a.size==length && a.allocatedSize==plan.size && a.heap==heap && a.heapOffset==(placed ? page : 0));
        CHECK(heap.usedSize==plan.size && a.storageMode==MTLStorageModeShared);
        auto set=[device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:nullptr];
        [set addAllocation:a];
        if (placed) {
            CHECK(![heap newAccelerationStructureWithSize:length offset:1]);
            CHECK(![heap newAccelerationStructureWithSize:length offset:3*page]);
            CHECK(![heap newAccelerationStructureWithSize:length]);
            auto alias=[heap newAccelerationStructureWithSize:length offset:page];
            CHECK(alias && alias.gpuResourceID._impl!=a.gpuResourceID._impl);
            CHECK([(id)a backing]==[(id)alias backing]);
            [set addAllocation:alias];
        } else CHECK(![heap newAccelerationStructureWithSize:length offset:0]);
        [set commit];
        // Committing any heap member makes the heap resident. Logical usage
        // is the union of its allocations, including overlapping aliases.
        CHECK(heap.allocatedSize==hd.size && heap.usedSize==plan.size);
        CHECK(set.allocatedSize==hd.size && set.allocationCount==(placed ? 2u : 1u));
        CHECK([set containsAllocation:a] && ![set containsAllocation:heap]);
        [set addAllocation:heap];
        [set commit];
        CHECK(set.allocatedSize==heap.allocatedSize && heap.usedSize==plan.size);
    }
    CHECK(!device.currentAllocatedSize);
}
}
int main()
{
    Events first,other;
    @autoreleasepool { verify(open(first),open(other)); }
    for (auto e:{first,other}) CHECK(!e.submissions && e.allocations==e.frees && e.maps==e.unmaps && e.closes==1);
    std::puts("PASS private AS storage, shared and placement heaps, alias residency, two argument types, device isolation and release");
}
