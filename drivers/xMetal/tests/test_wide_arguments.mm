// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalLibrary.h"
#import "../RecordedWork.hpp"
#include "TimelineChannel.hpp"
#include "xMetalGeneralCompute.hpp"
#include "A840Context.hpp"
#include <cmath>
#include <map>
#include <set>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
using Record=xmetal::air::GeneralComputeLayout::PointerRecord;

@interface xMetalDevice (WideArgumentsTest)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

namespace {
struct Trace {
    unsigned launches=0, copies=0, records=0, groupsX=1, groupsY=1;
    std::vector<uint64_t> direct,samples;
    std::vector<bool> filters;
    std::vector<std::vector<Record>> pointers;
    std::map<unsigned,uint32_t> regs;

    void inspect(HostChannel &host,uint64_t va,unsigned words,unsigned depth=0) {
        CHECK(depth<3 && words && words<=0xfffff);
        if (!depth) regs.clear();
        auto *p=reinterpret_cast<const uint32_t *>(host.translate(va,words*4,1));
        const unsigned start = (!depth && words >= sm8850gpu::context::prefixWords &&
            std::equal(sm8850gpu::context::prefix.begin(), sm8850gpu::context::prefix.end(), p))
            ? unsigned(sm8850gpu::context::prefixWords) : 0u;
        for (unsigned i=start;i<words;) {
            const auto h=p[i++],type=h>>28,n=h&(type==4 ? 127u : 16383u);
            CHECK((type==4 || type==7) && i+n<=words);
            if (type==4) {
                const auto reg=(h>>8)&0x3ffff;
                if (samples.size()>32 || filters.size()>16) {
                    if (reg==0xa9c0 && p[i]!=0x1fu) {
                        CHECK(regs.count(0xa9e8) && regs.count(0xa9e9));
                        if (!filters.empty()) CHECK(regs.count(0xa9ea) && regs.count(0xa9eb));
                    }
                    if (reg==0xab08 && p[i]!=0x1fu) CHECK(regs.count(0xa9c0) && regs.at(0xa9c0)!=0x1fu);
                }
                for (unsigned j=0;j<n;++j) regs[reg+j]=p[i+j];
            } else if (((h>>16)&127)==0x3f) {
                CHECK(n==3);
                inspect(host,p[i]|(uint64_t(p[i+1])<<32),p[i+2],depth+1);
            } else if (((h>>16)&127)==0x33) {
                CHECK(n==4 && p[i+1]==groupsX && p[i+2]==groupsY && p[i+3]==1);
                const auto count=regs.at(0xaa00);
                CHECK(count==direct.size()+pointers.size());
                const auto config=regs.at(0xa9bb);
                const bool bindless=samples.size()>32 || filters.size()>16;
                CHECK(bool(config&1)==bindless);
                if (samples.size()==32 && !bindless) {
                    CHECK(((config>>9)&255)==32 && ((config>>17)&31)==16 && ((config>>22)&127)==count);
                }
                auto at=regs.at(0xa9f8)|(uint64_t(regs.at(0xa9f9))<<32);
                auto *d=reinterpret_cast<const uint32_t *>(host.translate(at,count*64,1));
                for (unsigned k=0;k<count;++k,d+=16) {
                    const auto gpu=d[0]|(uint64_t(d[1]&0x1ffffu)<<32);
                    if (k<direct.size()) {
                        CHECK(gpu==direct[k]);
                        continue;
                    }
                    const auto &expected=pointers[k-direct.size()];
                    const auto bytes=expected.size()*sizeof(Record);
                    auto *table=host.translate(gpu,bytes,1);
                    CHECK(!std::memcmp(table,expected.data(),bytes));
                    bool immutable=false;
                    for (auto &bo:host.bos) if (bo.second.va==gpu)
                        immutable=bo.second.permissions==1 && bo.second.bytes>=bytes;
                    CHECK(immutable);
                    records+=expected.size();
                }
                CHECK(regs.at(0xa9ba)==(bindless ? 0 : samples.size()));
                if (!samples.empty()) {
                    if (bindless) {
                        CHECK(!((config>>9)&255) && !((config>>17)&31) && ((config>>22)&127)==count);
                        CHECK(!regs.count(0xa9e2) && !regs.count(0xa9e6));
                        const auto sets=filters.empty() ? 1u : 3u;
                        CHECK((config&3)==sets && regs.at(0xa9c0)==sets && regs.at(0xab08)==sets);
                        auto base=regs.at(0xa9e8)|(uint64_t(regs.at(0xa9e9))<<32);
                        const auto end=base-3+samples.size()*64;
                        CHECK((base&63)==3 && end+((filters.size()+3)/4)*64==at);
                        if (filters.empty()) CHECK(!regs.count(0xa9ea) && !regs.count(0xa9eb));
                        else {
                            auto states=regs.at(0xa9ea)|(uint64_t(regs.at(0xa9eb))<<32);
                            CHECK(states==(end|1u));
                            auto *v=reinterpret_cast<const uint32_t *>(host.translate(end,filters.size()*16,1));
                            for (bool linear:filters) {
                                CHECK(v[0]==(0x1242u | (linear ? 0x14u : 0u)));
                                CHECK(v[1]==(64u | (uint32_t(linear)<<29)) && !v[2] && !v[3]);
                                v+=4;
                            }
                        }
                        at=base-3;
                    } else {
                        CHECK(!regs.count(0xa9e8));
                        at=regs.at(0xa9e6)|(uint64_t(regs.at(0xa9e7))<<32);
                    }
                    d=reinterpret_cast<const uint32_t *>(host.translate(at,samples.size()*64,1));
                    std::set<uint64_t> checked;
                    for (auto sample:samples) {
                        CHECK(sample==(d[0]|(uint64_t(d[1]&0x1ffffu)<<32)));
                        if (bindless && checked.insert(sample).second) CHECK(host.translate(sample,4,3));
                        d+=16;
                    }
                }
                ++launches;
            }
            i+=n;
        }
    }
};

enum Trial { Normal, LateCopy, MissingRead, MissingWrite, WrongUsage, InvalidAddress,
             Misaligned, ShortLeaf, Overlap, MissingRow, ShortRow, WrongReadModifyWrite,
             ReadWriteOverlap, RepeatedWritable, PublicSlot31, LateParent, ParentOverlap };

void run(id<MTLDevice> device,id<MTLLibrary> library,NSString *name,
         unsigned rows,unsigned columns,Trial trial,Trace *trace,TimelineChannel *wire)
{
    const bool valid=trial==Normal || trial==LateCopy;
    const bool inPlace=[name isEqualToString:@"wideInPlace"];
    const bool readOnly=[name isEqualToString:@"wideRead"];
    const bool twoTables=!inPlace && !readOnly;
    const unsigned count=rows*columns;
    CHECK(count<=257 && rows<=5);
    NSError *error=nil;
    auto fn=[library newFunctionWithName:name];
    auto pipeline=[device newComputePipelineStateWithFunction:fn error:&error];
    auto queue=[device newCommandQueue];
    CHECK(fn && pipeline && queue && !error);
    auto buffer=[&](unsigned bytes) { return [device newBufferWithLength:bytes options:MTLResourceStorageModeShared]; };
    id<MTLBuffer> root=buffer(8192), leaf[5]{}, inputs[257]{}, outputs[257]{}, producer=buffer(256);
    CHECK(root && producer);
    auto cmd=[queue commandBuffer];
    const auto before=wire ? wire->snapshot().submissions : 0;
    const auto launches=trace ? trace->launches : 0;
    Trace expected;
    expected.direct.push_back(root.gpuAddress+16);
    if (readOnly) {
        outputs[0]=buffer(256);
        CHECK(outputs[0]);
        expected.direct.push_back(outputs[0].gpuAddress+16);
        std::memset(outputs[0].contents,0xff,256);
    }
    expected.pointers.resize(rows*(twoTables ? 2 : 1));
    for (unsigned row=0;row<rows;++row) {
        leaf[row]=rows==1 ? root : buffer(1024);
        CHECK(leaf[row]);
        if (rows>1) {
            auto &entry=static_cast<uint64_t *>(root.contents)[2+row];
            entry=leaf[row].gpuAddress+16;
            expected.direct.push_back(entry);
            if (row+1==rows && trial==ShortRow) entry=leaf[row].gpuAddress+1016;
        }
        auto *table=static_cast<uint64_t *>(leaf[row].contents)+2;
        for (unsigned col=0;col<columns;++col) {
            const unsigned k=row*columns+col;
            inputs[k]=buffer(256);
            CHECK(inputs[k]);
            const unsigned off=16*(1+k%4);
            table[col]=inputs[k].gpuAddress+off;
            expected.pointers[row].push_back({table[col],256-off,0});
            auto *values=static_cast<float *>(inputs[k].contents);
            std::fill_n(values,64,-100.f);
            for (unsigned j=0;j<(inPlace ? 8u : 2u);++j) values[off/4+j]=float(100*k+j);
            if (twoTables) {
                outputs[k]=buffer(256);
                CHECK(outputs[k]);
                std::fill_n(static_cast<float *>(outputs[k].contents),64,-200.f);
                table[columns+col]=outputs[k].gpuAddress+32;
                expected.pointers[rows+row].push_back({table[columns+col],224,0});
            }
        }
        if (row+1!=rows) continue;
        if (trial==Misaligned) table[columns-1]+=2;
        if (trial==InvalidAddress) table[columns-1]=0;
        if (trial==ShortLeaf) table[columns-1]=inputs[count-1].gpuAddress+256;
        if (trial==Overlap) table[2*columns-1]=table[columns];
        if (trial==ReadWriteOverlap) table[2*columns-1]=table[0]+16;
        if (trial==RepeatedWritable) table[columns-1]=table[0];
        if (trial==LateCopy) {
            // Only the last element changes. Checking the first eight bytes
            // of an argument array cannot detect this pending write.
            auto *last=table+columns-1;
            std::memcpy(producer.contents,last,8);
            *last=0;
            auto encoder=[cmd blitCommandEncoder];
            [encoder copyFromBuffer:producer sourceOffset:0 toBuffer:leaf[row]
                      destinationOffset:16+8*(columns-1) size:8];
            [encoder endEncoding];
        }
    }
    if (trace) {
        trace->samples.clear();
        trace->direct=expected.direct;
        trace->pointers=expected.pointers;
    }
    auto cs=[cmd computeCommandEncoder];
    [cs setComputePipelineState:pipeline];
    [cs setBuffer:root offset:16 atIndex:1];
    if (readOnly) [cs setBuffer:outputs[0] offset:16 atIndex:2];
    if (rows>1) for (unsigned y=0;y<rows;++y)
        if (trial!=MissingRow || y+1!=rows) [cs useResource:leaf[y] usage:MTLResourceUsageRead];
    for (unsigned k=0;k<count;++k) {
        MTLResourceUsage readUsage=MTLResourceUsageRead;
        if (trial==ReadWriteOverlap && k==0) readUsage|=MTLResourceUsageWrite;
        if (inPlace) readUsage=trial==WrongReadModifyWrite && k+1==count ? MTLResourceUsageWrite :
            MTLResourceUsageRead|MTLResourceUsageWrite;
        if (trial!=MissingRead || k+1!=count) [cs useResource:inputs[k] usage:readUsage];
        if (twoTables && (trial!=MissingWrite || k+1!=count))
            [cs useResource:outputs[k] usage:trial==WrongUsage && k+1==count ?
                                      MTLResourceUsageRead : MTLResourceUsageWrite];
    }
    const unsigned height=rows>1 ? rows : readOnly ? 1 : 2;
    const auto groups=columns==257 ? columns : 1u;
    if (trace) trace->groupsX=groups;
    [cs dispatchThreadgroups:MTLSizeMake(groups,1,1) threadsPerThreadgroup:MTLSizeMake(columns/groups,height,1)];
    [cs endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    if ((cmd.status==MTLCommandBufferStatusCompleted)!=valid)
        NSLog(@"%@ trial %u %@",name,unsigned(trial),cmd.error);
    CHECK((cmd.status==MTLCommandBufferStatusCompleted)==valid);
    if (trace) {
        CHECK(trace->launches==launches+unsigned(valid));
        CHECK(wire->snapshot().submissions==before+unsigned(valid)+unsigned(trial==LateCopy));
    } else for (unsigned k=0;k<count;++k) {
        const unsigned pos=4*(1+k%4);
        const auto *in=static_cast<const float *>(inputs[k].contents);
        for (unsigned j=0;j<64;++j) {
            const bool active=j>=pos && j<pos+(inPlace ? 8u : 2u);
            CHECK(in[j]==(active ? float(100*k+(j-pos)+(inPlace ? 2u : 0u)) : -100.f));
            if (twoTables) {
                const auto out=static_cast<const float *>(outputs[k].contents)[j];
                CHECK(out==(j>=8 && j<8+(rows>1 ? 1u : 2u) ? float(100*k+j-8+1) : -200.f));
            }
        }
        if (readOnly) CHECK(static_cast<float *>(outputs[0].contents)[k+4]==in[pos]);
    }
}

void nestedLeaf(id<MTLDevice> device,id<MTLLibrary> lib,NSString *name,Trial trial,
                Trace *trace,TimelineChannel *wire)
{
    const bool valid=trial==Normal;
    const bool fixedRow=[name isEqualToString:@"wideStaticRow"];
    const bool extra=[name isEqualToString:@"wideSlot33"];
    const bool many=[name isEqualToString:@"wideDynamicRows"];
    const unsigned rows=fixedRow ? 1 : many ? 64 : 15;
    const auto before=wire ? wire->snapshot().submissions : 0;
    const auto launches=trace ? trace->launches : 0;
    const auto records=trace ? trace->records : 0;
    NSError *error=nil;
    auto fn=[lib newFunctionWithName:name];
    auto pipeline=[device newComputePipelineStateWithFunction:fn error:&error];
    auto queue=[device newCommandQueue];
    auto buffer=[&](unsigned n) { return [device newBufferWithLength:n options:MTLResourceStorageModeShared]; };
    id<MTLBuffer> root=buffer(512), add=buffer(256), parents[64]{}, targets[256]{};
    CHECK(fn && pipeline && queue && root && add && !error);
    // Only the statically accessed parent is populated in the 64-row case.
    std::memset(root.contents,0,root.length);
    *static_cast<uint32_t *>(add.contents)=7;
    auto cmd=[queue commandBuffer];
    auto cs=[cmd computeCommandEncoder];
    [cs setComputePipelineState:pipeline];
    [cs setBuffer:root offset:0 atIndex:1];
    [cs setBuffer:add offset:0 atIndex:2];
    if (extra) [cs setBuffer:add offset:0 atIndex:3];
    if (trial==PublicSlot31) [cs setBuffer:add offset:0 atIndex:31];
    if (trace) {
        trace->groupsX=1;
        trace->samples.clear();
        trace->direct={root.gpuAddress,add.gpuAddress};
        if (extra) trace->direct.push_back(add.gpuAddress);
        trace->pointers.assign(many || extra ? 1 : rows,{});
    }
    for (unsigned y=0;y<rows;++y) {
        parents[y]=buffer(256);
        CHECK(parents[y]);
        auto &addr=static_cast<uint64_t *>(root.contents)[fixedRow ? 63 : y];
        addr=parents[y].gpuAddress;
        if (trial==Misaligned && y+1==rows) addr+=4;
        if (trial!=MissingRow || y+1!=rows) [cs useResource:parents[y] usage:MTLResourceUsageRead];
        if (trace && !many && !extra) trace->direct.push_back(addr);
        for (unsigned x=0;x<4;++x) {
            const unsigned k=4*y+x;
            targets[k]=buffer(256);
            CHECK(targets[k]);
            auto *words=static_cast<uint32_t *>(targets[k].contents);
            std::fill_n(words,64,1000+k);
            auto &ptr=static_cast<uint64_t *>(parents[y].contents)[x];
            ptr=targets[k].gpuAddress+16;
            if (trace) trace->pointers[many || extra ? 0 : y].push_back({ptr,240,0});
            MTLResourceUsage usage=MTLResourceUsageRead|MTLResourceUsageWrite;
            if (trial==MissingRead && k+1==4*rows) usage=MTLResourceUsageWrite;
            if (trial==MissingWrite && k+1==4*rows) usage=MTLResourceUsageRead;
            [cs useResource:targets[k] usage:usage];
        }
    }
    const unsigned groupsY=many ? 2 : 1;
    if (trace) trace->groupsY=groupsY;
    [cs dispatchThreadgroups:MTLSizeMake(1,groupsY,1) threadsPerThreadgroup:MTLSizeMake(4,rows/groupsY,1)];
    [cs endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(cmd.status==(valid ? MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError));
    if (trace) {
        CHECK(wire->snapshot().submissions==before+unsigned(valid));
        CHECK(trace->launches==launches+unsigned(valid) && trace->records==records+unsigned(valid)*4*rows);
    } else for (unsigned k=0;k<4*rows;++k) {
        const auto *words=static_cast<const uint32_t *>(targets[k].contents);
        for (unsigned i=0;i<64;++i) CHECK(words[i]==1000+k+(i==4 ? (extra ? 14u:7u) : 0u));
    }
}

void copyRows(id<MTLDevice> device,id<MTLLibrary> lib,Trial trial,Trace *trace,TimelineChannel *wire)
{
    const bool late=trial==LateParent || trial==LateCopy;
    const bool valid=trial==Normal || late;
    const auto before=wire ? wire->snapshot().submissions : 0;
    const auto launches=trace ? trace->launches : 0;
    const auto copies=trace ? trace->copies : 0;
    const auto records=trace ? trace->records : 0;
    NSError *error=nil;
    auto fn=[lib newFunctionWithName:@"wideCopyRows"];
    auto pipeline=[device newComputePipelineStateWithFunction:fn error:&error];
    auto queue=[device newCommandQueue];
    auto buffer=[&](unsigned n) { return [device newBufferWithLength:n options:MTLResourceStorageModeShared]; };
    id<MTLBuffer> root=buffer(520), upload=buffer(256), src=buffer(1024), parents[64]{}, outputs[256]{};
    CHECK(fn && pipeline && queue && root && upload && src && !error);
    auto *rows=static_cast<uint64_t *>(root.contents);
    rows[0]=0;
    auto cmd=[queue commandBuffer];
    if (trace) {
        trace->groupsX=1;
        trace->samples.clear();
        trace->direct={root.gpuAddress};
        trace->pointers.assign(2,{});
    }
    for (unsigned y=0;y<64;++y) {
        parents[y]=buffer(256);
        CHECK(parents[y]);
        rows[1+y]=parents[y].gpuAddress;
        auto *row=static_cast<uint64_t *>(parents[y].contents);
        for (unsigned x=0;x<4;++x) {
            const unsigned k=4*y+x;
            outputs[k]=buffer(256);
            CHECK(outputs[k]);
            std::memset(outputs[k].contents,0xff,256);
            static_cast<uint32_t *>(src.contents)[k]=k+10;
            row[x]=src.gpuAddress+k*4;
            row[x+4]=outputs[k].gpuAddress+16;
            if (trace) {
                trace->pointers[0].push_back({row[x],1024-4*k,0});
                trace->pointers[1].push_back({row[x+4],240,0});
            }
        }
    }
    auto &last=static_cast<uint64_t *>(parents[63].contents)[7];
    if (trial==Misaligned) rows[64]+=4;
    if (trial==ShortRow) rows[64]+=200;
    if (trial==InvalidAddress) last=0;
    if (trial==ParentOverlap) last=parents[0].gpuAddress;
    if (late) {
        auto &value=trial==LateParent ? rows[64] : last;
        std::memcpy(upload.contents,&value,8);
        value=0;
        auto blit=[cmd blitCommandEncoder];
        [blit copyFromBuffer:upload sourceOffset:0 toBuffer:trial==LateParent ? root : parents[63]
           destinationOffset:trial==LateParent ? 512 : 56 size:8];
        [blit endEncoding];
    }
    auto cs=[cmd computeCommandEncoder];
    [cs setComputePipelineState:pipeline];
    [cs setBuffer:root offset:0 atIndex:1];
    if (trial!=MissingRead) [cs useResource:src usage:MTLResourceUsageRead];
    for (unsigned y=0;y<64;++y) {
        MTLResourceUsage usage=MTLResourceUsageRead;
        if (trial==ParentOverlap && !y) usage|=MTLResourceUsageWrite;
        if (trial!=MissingRow || y!=63) [cs useResource:parents[y] usage:usage];
    }
    for (unsigned k=0;k<256;++k)
        if (trial!=MissingWrite || k!=255) [cs useResource:outputs[k] usage:MTLResourceUsageWrite];
    if (trace) trace->groupsY=2;
    [cs dispatchThreadgroups:MTLSizeMake(1,2,1) threadsPerThreadgroup:MTLSizeMake(4,32,1)];
    [cs endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(cmd.status==(valid ? MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError));
    if (trace) {
        CHECK(wire->snapshot().submissions==before+unsigned(valid)+unsigned(late));
        CHECK(trace->copies==copies+unsigned(late) && trace->launches==launches+unsigned(valid));
        CHECK(trace->records==records+(valid ? 512u : 0u));
    } else for (unsigned k=0;k<256;++k) {
        const auto *words=static_cast<const uint32_t *>(outputs[k].contents);
        for (unsigned i=0;i<64;++i) CHECK(words[i]==(i==4 ? k+17 : UINT32_MAX));
    }
}

// A table can repeat a read-only resource. Distinct offsets verify record
// lengths throughout the second page and up to the last descriptor.
void largeRead(id<MTLDevice> device,id<MTLLibrary> lib,unsigned count,Trace *trace,TimelineChannel *wire,
               bool privateTable=false)
{
    NSError *error=nil;
    auto fn=[lib newFunctionWithName:count==31 ? @"widePhysicalOverflow" : count==4096 ? @"widePageFit" : @"widePageOver"];
    auto pipeline=[device newComputePipelineStateWithFunction:fn error:&error];
    auto queue=[device newCommandQueue];
    auto root=[device newBufferWithLength:8*count options:MTLResourceStorageModeShared];
    auto src=[device newBufferWithLength:256 options:MTLResourceStorageModeShared];
    auto dst=[device newBufferWithLength:256 options:MTLResourceStorageModeShared];
    CHECK(fn && pipeline && queue && root && src && dst && !error);
    const bool valid=!trace || count*sizeof(Record)<=device.maxBufferLength;
    const auto launches=trace ? trace->launches : 0;
    const auto before=wire ? wire->snapshot().submissions : 0;
    const auto copies=trace ? trace->copies : 0;
    if (trace) {
        trace->samples.clear();
        trace->direct={root.gpuAddress,dst.gpuAddress};
        trace->pointers={{}};
        trace->pointers[0].reserve(count);
    }
    auto *table=static_cast<MTLGPUAddress *>(root.contents);
    for (unsigned i=0;i<count;++i) {
        const auto off=4*(i%64);
        table[i]=src.gpuAddress+off;
        if (trace) trace->pointers[0].push_back({table[i],256-off,0});
    }
    for (unsigned i=0;i<64;++i) static_cast<uint32_t *>(src.contents)[i]=i+77;
    std::memset(dst.contents,0xff,256);
    if (privateTable) {
        // Retire the upload separately so the builder must read a private BO
        // rather than forward an earlier CPU-visible copy from this batch.
        auto gpu=[device newBufferWithLength:root.length options:MTLResourceStorageModePrivate];
        CHECK(valid && gpu && gpu.storageMode==MTLStorageModePrivate);
        auto upload=[queue commandBuffer];
        auto blit=[upload blitCommandEncoder];
        [blit copyFromBuffer:root sourceOffset:0 toBuffer:gpu destinationOffset:0 size:root.length];
        [blit endEncoding];
        [upload commit];
        [upload waitUntilCompleted];
        CHECK(upload.status==MTLCommandBufferStatusCompleted);
        root=gpu;
        if (trace) trace->direct.front()=root.gpuAddress;
    }
    auto cmd=[queue commandBuffer];
    auto cs=[cmd computeCommandEncoder];
    [cs setComputePipelineState:pipeline];
    [cs setBuffer:root offset:0 atIndex:1];
    [cs setBuffer:dst offset:0 atIndex:2];
    [cs useResource:src usage:MTLResourceUsageRead];
    [cs dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
    [cs endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    if ((cmd.status==MTLCommandBufferStatusCompleted)!=valid) NSLog(@"wide page %u %@",count,cmd.error);
    CHECK((cmd.status==MTLCommandBufferStatusCompleted)==valid);
    if (trace) {
        CHECK(trace->launches==launches+unsigned(valid));
        CHECK(trace->copies==copies+(privateTable ? 2u : 0u));
        CHECK(wire->snapshot().submissions==before+unsigned(valid)+(privateTable ? 2u : 0u));
    } else for (unsigned i=0;i<64;++i) {
        const auto expected=count==31 ? 31*(i+77+15) : (count-1-i)%64+77;
        CHECK(static_cast<uint32_t *>(dst.contents)[i]==(i<32 ? expected : UINT32_MAX));
    }
}

// Verify the resource-ID table independently of the address-table fixtures.
void views(id<MTLDevice> device,id<MTLLibrary> library,NSString *name,Trace *trace,
           TimelineChannel *wire,bool wrong)
{
    const bool cube=[name isEqualToString:@"tableCube"];
    const bool volume=[name isEqualToString:@"tableVolume"];
    const bool layers=[name isEqualToString:@"tableLayers"];
    const bool integer=[name isEqualToString:@"tableUint"];
    const bool depth=[name isEqualToString:@"tableDepth"];
    const unsigned bytes=integer ? 2u : 4u;
    const unsigned side=16;
    NSError *error=nil;
    auto fn=[library newFunctionWithName:name];
    auto pipeline=[device newComputePipelineStateWithFunction:fn error:&error];
    auto queue=[device newCommandQueue];
    CHECK(fn && pipeline && queue && !error);
    auto texture=[&](bool write,bool invalid) {
        auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:
            integer ? MTLPixelFormatR16Uint : (depth && !write) ? MTLPixelFormatDepth32Float :
            MTLPixelFormatRGBA8Unorm width:side height:side mipmapped:NO];
        desc.storageMode=MTLStorageModeShared;
        desc.usage=write ? MTLTextureUsageShaderWrite : MTLTextureUsageShaderRead;
        if (invalid) {
            desc.pixelFormat=MTLPixelFormatRGBA8Unorm;
        } else if (cube && !write) {
            desc.textureType=MTLTextureTypeCube;
        } else if (volume) {
            desc.textureType=MTLTextureType3D;
            desc.depth=2;
        } else if (layers) {
            desc.textureType=MTLTextureType2DArray;
            desc.arrayLength=2;
        } else if (depth && !write) {
            desc.storageMode=MTLStorageModePrivate;
            desc.usage|=MTLTextureUsageRenderTarget;
        }
        return [device newTextureWithDescriptor:desc];
    };
    auto a=texture(false,false), b=texture(false,wrong), output=texture(true,false);
    auto root=[device newBufferWithLength:256 options:MTLResourceStorageModeShared];
    if (!a || !b || !output) NSLog(@"%@ missing view",name);
    CHECK(a && b && output && root);
    auto *tokens=static_cast<MTLResourceID *>(root.contents)+2;
    tokens[0]=a.gpuResourceID;
    tokens[1]=b.gpuResourceID;
    id<MTLSamplerState> states[2]{};
    if (cube) {
        auto desc=[MTLSamplerDescriptor new];
        desc.supportArgumentBuffers=YES;
        states[0]=[device newSamplerStateWithDescriptor:desc];
        desc.minFilter=desc.magFilter=MTLSamplerMinMagFilterLinear;
        states[1]=[device newSamplerStateWithDescriptor:desc];
        CHECK(states[0] && states[1]);
        tokens[2]=states[0].gpuResourceID;
        tokens[3]=states[1].gpuResourceID;
    }
    tokens[cube ? 4 : 2]=output.gpuResourceID;
    auto cmd=[queue commandBuffer];
    const auto launches=trace ? trace->launches : 0;
    const auto before=wire ? wire->snapshot().submissions : 0;
    auto region=[&](unsigned plane) { return MTLRegionMake3D(0,0,volume ? plane : 0,side,side,1); };
    if (trace) {
        trace->direct={root.gpuAddress+16,[(xMetalTexture *)output backing]->gpuAddress()};
        trace->samples={[(xMetalTexture *)a backing]->gpuAddress(),[(xMetalTexture *)b backing]->gpuAddress()};
        trace->pointers.clear();
    } else for (unsigned i=0;i<2;++i) {
        auto input=i ? b : a;
        if (depth) {
            auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
            pass.depthAttachment.texture=input;
            pass.depthAttachment.loadAction=MTLLoadActionClear;
            pass.depthAttachment.storeAction=MTLStoreActionStore;
            pass.depthAttachment.clearDepth=i ? 0.75 : 0.25;
            [[cmd renderCommandEncoderWithDescriptor:pass] endEncoding];
            continue;
        }
        for (unsigned plane=0;plane<(cube ? 6u : volume || layers ? 2u : 1u);++plane) {
            uint8_t pixels[side*side*4]{};
            for (unsigned j=0;j<side*side;++j) pixels[bytes*j]=40+i*20+plane*3;
            [input replaceRegion:region(plane) mipmapLevel:0 slice:volume ? 0 : plane
                       withBytes:pixels bytesPerRow:side*bytes bytesPerImage:side*side*bytes];
        }
    }
    auto cs=[cmd computeCommandEncoder];
    [cs setComputePipelineState:pipeline];
    [cs setBuffer:root offset:16 atIndex:1];
    [cs useResource:a usage:MTLResourceUsageRead];
    [cs useResource:b usage:MTLResourceUsageRead];
    [cs useResource:output usage:MTLResourceUsageWrite];
    [cs dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(side,side,1)];
    [cs endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    if ((cmd.status==MTLCommandBufferStatusCompleted)==wrong) NSLog(@"%@ wrong=%d %@",name,wrong,cmd.error);
    CHECK((cmd.status==MTLCommandBufferStatusCompleted)!=wrong);
    if (trace) {
        CHECK(trace->launches==launches+unsigned(!wrong));
        CHECK(wire->snapshot().submissions==before+unsigned(!wrong));
    } else for (unsigned plane=0;plane<(volume || layers ? 2u : 1u);++plane) {
        uint8_t pixels[side*side*4]{};
        [output getBytes:pixels bytesPerRow:side*bytes bytesPerImage:side*side*bytes
              fromRegion:region(plane) mipmapLevel:0 slice:volume ? 0 : plane];
        for (unsigned y=0;y<side;++y) for (unsigned x=0;x<side;++x) {
            if ((volume || layers) && (y&1)!=plane) continue;
            const auto expected=depth ? (x&1)*255 : 40+(x&1)*20+(cube ? y&1 : plane)*3+unsigned(integer);
            CHECK(pixels[(y*side+x)*bytes]==expected);
        }
    }
}

void manyTextures(id<MTLDevice> device,id<MTLLibrary> lib,bool sample,Trial trial,
                  Trace *trace,TimelineChannel *wire)
{
    const auto before=wire ? wire->snapshot().submissions : 0;
    const auto launches=trace ? trace->launches : 0;
    const unsigned outputs=sample ? 1 : 31;
    const unsigned threads=sample ? 32 : 31;
    const bool valid=trial==Normal;
    NSError *error=nil;
    auto fn=[lib newFunctionWithName:sample ? @"expandedSample" : @"expandedTextures"];
    auto pipeline=[device newComputePipelineStateWithFunction:fn error:&error];
    auto queue=[device newCommandQueue];
    auto root=[device newBufferWithLength:512 options:MTLResourceStorageModeShared];
    CHECK(fn && pipeline && queue && root && !error);
    auto *tokens=static_cast<MTLResourceID *>(root.contents);
    auto cmd=[queue commandBuffer];
    auto cs=[cmd computeCommandEncoder];
    [cs setComputePipelineState:pipeline];
    [cs setBuffer:root offset:0 atIndex:1];
    if (trace) {
        trace->direct={root.gpuAddress};
        trace->pointers.clear();
        trace->samples.clear();
        trace->groupsX=trace->groupsY=1;
    }
    id<MTLTexture> textures[63]{};
    id<MTLSamplerState> samplers[16]{};
    if (sample) {
        auto desc=[MTLSamplerDescriptor new];
        desc.supportArgumentBuffers=YES;
        for (unsigned i=0;i<16;++i) {
            samplers[i]=[device newSamplerStateWithDescriptor:desc];
            CHECK(samplers[i]);
            tokens[32+i]=samplers[i].gpuResourceID;
        }
        if (trial==InvalidAddress) tokens[47]={};
    }
    auto region=MTLRegionMake2D(0,0,32,16);
    std::array<uint8_t,32*16*4> pixels{};
    for (unsigned i=0;i<32+outputs;++i) {
        const bool write=i>=32;
        auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
              width:32 height:16 mipmapped:NO];
        desc.storageMode=MTLStorageModeShared;
        desc.usage=write ? MTLTextureUsageShaderWrite : MTLTextureUsageShaderRead;
        if (write && !sample) desc.usage|=MTLTextureUsageShaderRead;
        auto tex=textures[i]=[device newTextureWithDescriptor:desc];
        CHECK(tex);
        tokens[i+(write && sample ? 16 : 0)]=tex.gpuResourceID;
        if (trace) {
            auto *backing=[(xMetalTexture *)tex backing];
            CHECK(backing);
            (write ? trace->direct : trace->samples).push_back(backing->gpuAddress());
        } else {
            pixels.fill(write ? 3 : 20+i);
            [tex replaceRegion:region mipmapLevel:0 withBytes:pixels.data() bytesPerRow:128];
        }
        MTLResourceUsage usage=write ? MTLResourceUsageWrite : MTLResourceUsageRead;
        if (write && !sample && !(trial==WrongUsage && i==62)) usage|=MTLResourceUsageRead;
        if ((trial!=MissingRead || i!=31) && (trial!=MissingWrite || i!=62))
            [cs useResource:tex usage:usage];
    }
    if (trial==Overlap) tokens[62]=tokens[61];
    [cs dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(threads,1,1)];
    [cs endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    CHECK(cmd.status==(valid ? MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError));
    if (trace) {
        CHECK(trace->launches==launches+unsigned(valid));
        CHECK(wire->snapshot().submissions==before+unsigned(valid));
    } else for (unsigned i=0;i<outputs;++i) {
        [textures[32+i] getBytes:pixels.data() bytesPerRow:128 fromRegion:region mipmapLevel:0];
        for (unsigned j=0;j<pixels.size();++j) {
            const unsigned expected=sample ? (j<128 ? 51-j/4 : 3u) : (j<4 ? 54-i : 3u);
            CHECK(pixels[j]==expected);
        }
    }
}

void mixed(id<MTLDevice> device,id<MTLLibrary> lib,Trial trial,Trace *trace,TimelineChannel *wire)
{
    const auto before=wire ? wire->snapshot().submissions : 0;
    const auto launches=trace ? trace->launches : 0;
    NSError *error=nil;
    auto fn=[lib newFunctionWithName:@"mixedViews"];
    auto ps=[device newComputePipelineStateWithFunction:fn error:&error];
    if (error) NSLog(@"mixedViews %@",error);
    auto root=[device newBufferWithLength:48 options:MTLResourceStorageModeShared];
    auto queue=[device newCommandQueue];
    CHECK(fn && ps && !error && root && queue);
    auto *tokens=static_cast<MTLResourceID *>(root.contents)+2;
    auto sampler=[MTLSamplerDescriptor new];
    auto direct=[device newSamplerStateWithDescriptor:sampler];
    sampler.supportArgumentBuffers=YES;
    sampler.minFilter=sampler.magFilter=MTLSamplerMinMagFilterLinear;
    auto indirect=[device newSamplerStateWithDescriptor:sampler];
    CHECK(direct && indirect);
    tokens[2]=trial==InvalidAddress ? MTLResourceID{} : indirect.gpuResourceID;
    auto cmd=[queue commandBuffer];
    auto cs=[cmd computeCommandEncoder];
    [cs setComputePipelineState:ps];
    [cs setBuffer:root offset:16 atIndex:3];
    [cs setSamplerState:direct atIndex:1];
    id<MTLTexture> tex[5]{};
    std::array<uint8_t,32*16*4> pixels{};
    const auto region=MTLRegionMake2D(0,0,32,16);
    if (trace) {
        trace->direct={root.gpuAddress+16};
        trace->pointers.clear();
        trace->samples.clear();
        trace->groupsX=trace->groupsY=1;
    }
    for (unsigned i=0;i<5;++i) {
        const bool write=i>=3;
        auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:i==4 ? MTLPixelFormatR8Unorm : MTLPixelFormatRGBA8Unorm
              width:32 height:16 mipmapped:NO];
        desc.storageMode=MTLStorageModeShared;
        desc.usage=write ? MTLTextureUsageShaderWrite : MTLTextureUsageShaderRead;
        tex[i]=[device newTextureWithDescriptor:desc];
        CHECK(tex[i]);
        if (trace) {
            auto *b=[(xMetalTexture *)tex[i] backing];
            CHECK(b);
            (write ? trace->direct : trace->samples).push_back(b->gpuAddress());
        } else {
            pixels.fill(write ? 9 : 70+i);
            [tex[i] replaceRegion:region mipmapLevel:0 withBytes:pixels.data() bytesPerRow:128];
        }
        if (i==0 || i==3) [cs setTexture:tex[i] atIndex:i/3];
        else {
            tokens[i-1]=tex[i].gpuResourceID;
            if ((trial!=MissingRead || i!=2) && (trial!=MissingWrite || !write))
                [cs useResource:tex[i] usage:write ? MTLResourceUsageWrite : MTLResourceUsageRead];
        }
    }
    if (trial==Overlap) tokens[3]=tex[3].gpuResourceID;
    [cs dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
    [cs endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    const bool valid=trial==Normal;
    if (valid && cmd.error) NSLog(@"mixedViews dispatch %@",cmd.error);
    CHECK(cmd.status==(valid ? MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError));
    if (trace) {
        CHECK(trace->launches==launches+unsigned(valid));
        CHECK(wire->snapshot().submissions==before+unsigned(valid));
    } else for (unsigned i=3;i<=4;++i) {
        const unsigned pitch=i==3 ? 128 : 32;
        [tex[i] getBytes:pixels.data() bytesPerRow:pitch fromRegion:region mipmapLevel:0];
        for (unsigned j=0;j<16*pitch;++j)
            CHECK(pixels[j]==(j>=pitch ? 9u : i==4 ? 70u : 71u+(j/4)%2));
    }
}

enum class SampleTrial { Normal, Late, Private, Missing, WriteOnly, InvalidID, Truncated, WrongType, SmallBO, BadState, LateState, PrivateState };
constexpr unsigned million=1u<<20;

// Distinct payloads for the first 256 IDs, plus one ID unique to the
// final slot. A truncated high index must never resolve to that ID.
static unsigned sampleOwner(unsigned index,unsigned count)
{
    if (count!=million) return index;
    return index+1==count ? 256u : (index^(index>>8)^(index>>16))&255u;
}
static std::array<uint8_t,4> samplePixel(unsigned n)
{
    return {uint8_t(n),uint8_t(n>>8),uint8_t(n*73+19),255};
}

enum class ReadKind { Color, UInt, Layer, Line, Volume, Cube, Cubes, TypedTail };
void sampleTable(id<MTLDevice> device,id<MTLLibrary> lib,unsigned count,SampleTrial trial,
                 Trace *trace,TimelineChannel *wire,bool filtered=false,bool wideStates=false,bool mixedState=false,
                 ReadKind kind=ReadKind::Color,unsigned stateRange=0,bool inlined=false)
{
    const bool privateState=trial==SampleTrial::PrivateState;
    const bool integer=kind==ReadKind::UInt, layered=kind==ReadKind::Layer;
    const bool line=kind==ReadKind::Line, volume=kind==ReadKind::Volume;
    const bool cubes=kind==ReadKind::Cubes, cube=cubes || kind==ReadKind::Cube;
    const unsigned slices=cube ? (cubes ? 12 : 6) : volume || layered ? 3 : 1;
    const bool tail=kind==ReadKind::TypedTail;
    CHECK(!tail || count==129);
    CHECK(kind==ReadKind::Color || (!filtered && (count==33 || count==129)));
    const bool late=trial==SampleTrial::Late, privateTable=trial==SampleTrial::Private;
    const bool lateState=trial==SampleTrial::LateState;
    const bool valid=trial==SampleTrial::Normal || late || lateState || privateTable || privateState;
    const auto before=wire ? wire->snapshot().submissions : 0;
    const auto launches=trace ? trace->launches : 0;
    const auto copies=trace ? trace->copies : 0;
    NSError *error=nil;
    auto name=count==33 ? @"sampleOverflow" : count==128 ? @"bindlessRead128" :
              count==129 ? @"bindlessRead129" : count==million ? @"bindlessReadMillion" : @"bindlessReadTooMany";
    const bool fixed=filtered && count==129 && !stateRange;
    if (filtered) name=fixed ? @"bindlessFilterInline" : count==33 ? @"bindlessFilter33" :
                       count==128 ? @"bindlessFilter128" : @"bindlessFilterMillion";
    const unsigned ns=stateRange ? stateRange : wideStates ? (count==128 ? 128 : 17) : 2;
    if (tail) name=@"csTypedTail";
    else if (integer) name=count==33 ? @"csUnsigned33" : @"csUnsigned129";
    else if (layered) name=count==33 ? @"csReadLayer33" : @"csReadLayer129";
    else if (line) name=count==33 ? @"csReadLine33" : @"csReadLine129";
    else if (volume) name=count==33 ? @"csReadVolume33" : @"csReadVolume129";
    else if (cubes) name=count==33 ? @"csReadCubes33" : @"csReadCubes129";
    else if (cube) name=count==33 ? @"csReadCube33" : @"csReadCube129";
    else if (inlined) name=mixedState ? @"inlineStateSplit" : stateRange==128 ? @"inlineState128" : @"inlineState129";
    else if (stateRange) name=stateRange==million ? @"wideStateMillion" : mixedState ? @"wideStateSplit" : @"wideState129";
    else if (mixedState) name=@"mixedState17";
    else if (wideStates) name=count==1 ? @"oneView17" : count==17 ? @"wideState17" : @"wideState128";
    auto fn=[lib newFunctionWithName:name];
    CHECK(fn);
    auto pipeline=[device newComputePipelineStateWithFunction:fn error:&error];
    if (trace && count==million+1) {
        CHECK(!pipeline && error && wire->snapshot().submissions==before);
        return;
    }
    if (!pipeline) NSLog(@"%@ %@",name,error);
    auto queue=[device newCommandQueue];
    const auto entries=count-unsigned(!stateRange && trial==SampleTrial::Truncated);
    const unsigned lanes=stateRange==million ? 32 : wideStates ? ns : count==million ? 32 : count;
    const unsigned owners=count==million ? 257 : count;
    CHECK(owners<=257);
    auto root=[device newBufferWithLength:entries*8+16 options:MTLResourceStorageModeShared];
    auto dst=[device newBufferWithLength:(lanes+2)*16 options:MTLResourceStorageModeShared];
    CHECK(pipeline && queue && root && dst && !error);
    auto *tokens=static_cast<MTLResourceID *>(root.contents)+2;
    auto *values=static_cast<float *>(dst.contents);
    std::fill_n(values,4*(lanes+2),-1.f);
    if (trace) {
        trace->samples.clear();
        trace->pointers.clear();
        trace->groupsX=trace->groupsY=1;
    }
    auto cmd=[queue commandBuffer];
    id<MTLBuffer> states=nil;
    __attribute__((objc_precise_lifetime)) NSArray *live=nil;
    if (filtered && !fixed) {
        auto d=[MTLSamplerDescriptor new];
        d.supportArgumentBuffers=YES;
        auto nearest=[device newSamplerStateWithDescriptor:d];
        d.minFilter=d.magFilter=MTLSamplerMinMagFilterLinear;
        auto linear=[device newSamplerStateWithDescriptor:d];
        CHECK(nearest && linear && nearest.gpuResourceID._impl && linear.gpuResourceID._impl);
        live=@[nearest,linear];
        MTLResourceID ids[]={nearest.gpuResourceID,linear.gpuResourceID};
        const auto length=ns-unsigned(stateRange && trial==SampleTrial::Truncated);
        states=[device newBufferWithLength:8*length options:MTLResourceStorageModeShared];
        CHECK(states && live.count==2);
        auto *p=static_cast<MTLResourceID *>(states.contents);
        for (unsigned j=0;j<length;++j) p[j]=ids[j&1];
        if (privateState) {
            auto gpu=[device newBufferWithLength:states.length options:MTLResourceStorageModePrivate];
            auto upload=[queue commandBuffer];
            auto blit=[upload blitCommandEncoder];
            [blit copyFromBuffer:states sourceOffset:0 toBuffer:gpu destinationOffset:0 size:states.length];
            [blit endEncoding];
            [upload commit];
            [upload waitUntilCompleted];
            CHECK(upload.status==MTLCommandBufferStatusCompleted);
            states=gpu;
        }
        if (lateState) {
            p[ns-1]={};
            auto upload=[device newBufferWithBytes:ids length:sizeof(ids) options:MTLResourceStorageModeShared];
            CHECK(upload);
            auto blit=[cmd blitCommandEncoder];
            [blit copyFromBuffer:upload sourceOffset:8*((ns-1)&1) toBuffer:states destinationOffset:8*(ns-1) size:8];
            [blit endEncoding];
        }
    }
    @autoreleasepool {
        auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                 width:32 height:16 mipmapped:NO];
        desc.storageMode=MTLStorageModeShared;
        desc.usage=MTLTextureUsageShaderRead;
        if (integer) desc.pixelFormat=MTLPixelFormatR16Uint;
        if (layered) {
            desc.textureType=MTLTextureType2DArray;
            desc.arrayLength=3;
        } else if (cube) {
            desc.textureType=cubes ? MTLTextureTypeCubeArray : MTLTextureTypeCube;
            desc.width=desc.height;
            if (cubes) desc.arrayLength=2;
        } else if (volume) {
            desc.textureType=MTLTextureType3D;
            desc.depth=3;
        } else if (line) {
            desc.textureType=MTLTextureType1D;
            desc.height=1;
        }
        id<MTLTexture> textures[257]{};
        std::array<MTLResourceID,257> ids{};
        std::array<uint64_t,257> gpu{};
        for (unsigned i=0;i<owners;++i) {
            if (tail && i+1==owners) desc.pixelFormat=MTLPixelFormatR16Uint;
            if (trial==SampleTrial::WrongType && i+1==owners) {
                if (layered || line || volume || cube) {
                    desc.textureType=MTLTextureType2D;
                    desc.depth=1;
                    desc.arrayLength=1;
                } else desc.pixelFormat=integer ? MTLPixelFormatRGBA8Unorm : MTLPixelFormatR16Uint;
            }
            auto tex=textures[i]=[device newTextureWithDescriptor:desc];
            CHECK(tex && tex.gpuResourceID._impl);
            ids[i]=tex.gpuResourceID;
            if (trace) {
                auto backing=[(xMetalTexture *)tex backing];
                CHECK(backing);
                gpu[i]=backing->gpuAddress();
            } else if (integer || (tail && i+1==owners)) {
                const uint16_t raw=0x8011u+113*i;
                [tex replaceRegion:MTLRegionMake2D(0,0,1,1) mipmapLevel:0 withBytes:&raw bytesPerRow:2];
            } else if (slices>1 || line) {
                for (unsigned layer=0;layer<slices;++layer) {
                    const auto raw=samplePixel(i+173*layer);
                    const auto region=MTLRegionMake3D(0,0,volume ? layer : 0,1,1,1);
                    [tex replaceRegion:region mipmapLevel:0 slice:volume ? 0 : layer
                             withBytes:raw.data() bytesPerRow:line ? 0 : 4 bytesPerImage:line ? 0 : 4];
                }
            } else {
                const auto pixel=samplePixel(i);
                std::array<uint8_t,8> pair{};
                std::copy(pixel.begin(),pixel.end(),pair.begin()+(filtered ? 4 : 0));
                [tex replaceRegion:MTLRegionMake2D(0,0,2,1) mipmapLevel:0 withBytes:pair.data() bytesPerRow:8];
            }
        }
        if (trace) trace->samples.reserve(count);
        for (unsigned i=0;i<entries;++i) {
            const auto owner=sampleOwner(i,count);
            tokens[i]=ids[owner];
            if (trace) trace->samples.push_back(gpu[owner]);
        }
        if (trial==SampleTrial::InvalidID) tokens[count-1]={};
        // A repeated ID must be checked against the new span's numeric type.
        if (tail && trial==SampleTrial::WrongType) tokens[count-1]=tokens[0];
        if (trial==SampleTrial::BadState) static_cast<MTLResourceID *>(states.contents)[ns-1]=ids[0];
        if (late) {
            auto upload=[device newBufferWithBytes:&tokens[count-1] length:8 options:MTLResourceStorageModeShared];
            CHECK(upload);
            tokens[count-1]={};
            auto blit=[cmd blitCommandEncoder];
            [blit copyFromBuffer:upload sourceOffset:0 toBuffer:root destinationOffset:16+8*(count-1) size:8];
            [blit endEncoding];
        }
        if (privateTable) {
            auto gpu=[device newBufferWithLength:root.length options:MTLResourceStorageModePrivate];
            CHECK(gpu && gpu.storageMode==MTLStorageModePrivate);
            auto upload=[queue commandBuffer];
            auto blit=[upload blitCommandEncoder];
            [blit copyFromBuffer:root sourceOffset:0 toBuffer:gpu destinationOffset:0 size:root.length];
            [blit endEncoding];
            [upload commit];
            [upload waitUntilCompleted];
            CHECK(upload.status==MTLCommandBufferStatusCompleted);
            root=gpu;
        }
        if (trace) trace->direct={root.gpuAddress+16,dst.gpuAddress+16};
        auto cs=[cmd computeCommandEncoder];
        [cs setComputePipelineState:pipeline];
        [cs setBuffer:root offset:16 atIndex:1];
        [cs setBuffer:dst offset:16 atIndex:2];
        if (fixed && trace) trace->filters={false};
        if (filtered && !fixed) {
            [cs setBuffer:states offset:0 atIndex:3];
            if (mixedState) [cs setSamplerState:live[0] atIndex:15];
            if (trace) {
                trace->direct.push_back(states.gpuAddress);
                if (mixedState) trace->filters.push_back(false);
                if (inlined) trace->filters.push_back(true);
                for (unsigned j=0;j<ns;++j) trace->filters.push_back(j&1);
            }
        }
        for (unsigned i=0;i<owners;++i) {
            if (trial==SampleTrial::Missing && i+1==owners) continue;
            [cs useResource:textures[i] usage:trial==SampleTrial::WriteOnly && i+1==owners ?
                                            MTLResourceUsageWrite : MTLResourceUsageRead];
        }
        [cs dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(lanes,1,1)];
        [cs endEncoding];
    }
    // Drop all application texture references before the retained command
    // resolves the final IDs. Retirement must still find every backing BO.
    [cmd commit];
    [cmd waitUntilCompleted];
    if (valid && cmd.error) NSLog(@"%@ trial %u %@",name,unsigned(trial),cmd.error);
    CHECK(cmd.status==(valid ? MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError));
    if (trace) {
        // One upload and a readback per command page (146 copies of 4 KiB).
        constexpr unsigned perPage=(4096/28)*4096/8;
        trace->filters.clear();
        const auto extra=privateTable ? 1u+(count+perPage-1)/perPage :
                         privateState ? 1u+(ns+perPage-1)/perPage : unsigned(late || lateState);
        CHECK(trace->launches==launches+unsigned(valid) && trace->copies==copies+extra);
        CHECK(wire->snapshot().submissions==before+unsigned(valid)+extra);
    } else {
        for (unsigned i=0;i<lanes;++i) {
            const unsigned k=stateRange ? i%count : count==1 ? 0 : count==128 ? 127-i : count==million ? 1048575-33825*i : i;
            if (integer || tail) {
                uint32_t raw[4]{};
                std::memcpy(raw,values+4*(i+1),sizeof(raw));
                if (tail) CHECK(raw[0]==(i&127) && raw[1]==0x8011u+113*128);
                else CHECK(raw[0]==0x8011u+113*(count-1-i) && !raw[1]);
                CHECK(!raw[2] && raw[3]==1);
                continue;
            }
            const auto expected=samplePixel(slices>1 || line ? count-1-i+173*(i%slices) : sampleOwner(k,count));
            float factor=filtered && !fixed && (i&1) ? (mixedState ? 0.75f : 0.5f) : 1.f;
            if (inlined) factor=.5f*factor+.25f;
            for (unsigned j=0;j<4;++j)
                CHECK(std::abs(values[4*(i+1)+j]*255.f-float(expected[j])*factor)<
                      (filtered ? 0.51f : volume ? 0.13f : 0.01f));
        }
        for (unsigned j=0;j<4;++j) CHECK(values[j]==-1.f && values[4*(lanes+1)+j]==-1.f);
    }
}

void sampleTables(id<MTLDevice> device,id<MTLLibrary> lib,Trace *trace,TimelineChannel *wire)
{
    // Test the explicit descriptor prefix and the compact span separately.
    // Integer values above INT16_MAX expose signed or normalized fetches.
    for (auto kind:{ReadKind::UInt,ReadKind::Layer,ReadKind::Line,ReadKind::Volume,ReadKind::Cube,ReadKind::Cubes})
    for (unsigned n:{33u,129u}) {
        auto run=[&](SampleTrial which) {
            @autoreleasepool { sampleTable(device,lib,n,which,trace,wire,false,false,false,kind); }
        };
        for (auto trial:{SampleTrial::Normal,SampleTrial::Late,SampleTrial::Private}) run(trial);
        if (trace) for (auto trial:{SampleTrial::Missing,SampleTrial::WriteOnly,SampleTrial::InvalidID,
                                  SampleTrial::Truncated,SampleTrial::WrongType}) run(trial);
    }
    for (auto trial:{SampleTrial::Normal,SampleTrial::Late,SampleTrial::WrongType}) @autoreleasepool {
        if (trace || trial!=SampleTrial::WrongType)
            sampleTable(device,lib,129,trial,trace,wire,false,false,false,ReadKind::TypedTail);
    }
    puts(trace ? "PASS integer tail after 128 float views, 2 PM4 dispatches, 1 late ID, cross-type reuse rejected" :
                 "PASS Apple GPU integer tail after 128 float views, 258 mixed texels and guards");
    puts(trace ? "PASS 33/129 uint, layered, 1D, 3D, cube and cube array reads, 36 PM4 dispatches, 12 private tables, 12 late IDs, 60 rejections" :
                 "PASS Apple GPU 33/129 uint, layered, 1D, 3D, cube and cube array reads, 2916 texels and output guards");
    // Exercise transitions between the ordinary texture table and set 0.
    if (trace) manyTextures(device,lib,true,Normal,trace,wire);
    for (unsigned n:{33u,128u,129u,million}) {
        for (auto t:{SampleTrial::Normal,SampleTrial::Late,SampleTrial::Private})
            @autoreleasepool { sampleTable(device,lib,n,t,trace,wire); }
        if (trace) for (auto t:{SampleTrial::Missing,SampleTrial::WriteOnly,SampleTrial::InvalidID,
                               SampleTrial::Truncated,SampleTrial::WrongType})
            @autoreleasepool { sampleTable(device,lib,n,t,trace,wire); }
    }
    if (trace) {
        sampleTable(device,lib,million+1,SampleTrial::Normal,trace,wire);
        manyTextures(device,lib,true,Normal,trace,wire);
        puts("PASS 32/33/128/129/1048576/32 transition, 12 bindless launches, 4 private tables, 4 late IDs, 20 binding and 1 capacity rejection");
    } else puts("PASS Apple GPU 33/128/129/1048576 texture reads, private tables, late IDs, values and guards");
    for (unsigned n:{33u,128u,million}) {
        for (auto t:{SampleTrial::Normal,SampleTrial::LateState})
            @autoreleasepool { sampleTable(device,lib,n,t,trace,wire,true); }
        if (trace) for (auto t:{SampleTrial::BadState,SampleTrial::Missing})
            @autoreleasepool { sampleTable(device,lib,n,t,trace,wire,true); }
    }
    @autoreleasepool { sampleTable(device,lib,129,SampleTrial::Normal,trace,wire,true); }
    for (unsigned n:{129u,145u,million}) {
        const bool split=n==145;
        const auto run=[&](SampleTrial trial) {
            @autoreleasepool { sampleTable(device,lib,split ? 129u : 1u,trial,trace,wire,true,true,split,ReadKind::Color,n); }
        };
        run(SampleTrial::Normal);
        run(SampleTrial::LateState);
        if (n!=million) run(SampleTrial::PrivateState);
        if (trace) {
            run(SampleTrial::BadState);
            run(SampleTrial::Truncated);
            run(SampleTrial::Missing);
        }
    }
    puts(trace ? "PASS sampler ranges 129, split 17+128 with direct 15, 1048576, 8 PM4 launches, 2 private tables, 3 late IDs, 9 rejections" :
                 "PASS Apple GPU sampler ranges 129, split 17+128 with direct 15, 1048576, 886 filtered results and guards");
    for (unsigned n:{128u,129u,145u}) {
        const bool split=n==145;
        const auto run=[&](SampleTrial trial) {
            @autoreleasepool { sampleTable(device,lib,split ? 129u : 1u,trial,trace,wire,
                                           true,true,split,ReadKind::Color,n,true); }
        };
        run(SampleTrial::Normal);
        run(SampleTrial::LateState);
        run(SampleTrial::PrivateState);
        if (trace) {
            run(SampleTrial::BadState);
            run(SampleTrial::Truncated);
            run(SampleTrial::Missing);
        }
    }
    puts(trace ? "PASS inline plus 128, 129, split 17+128 with direct 15, 9 PM4 launches, 3 private, 3 late, 9 rejections" :
                 "PASS Apple inline and dynamic sampler ranges, 1206 filtered results and guards");
    for (unsigned count:{1u,17u,128u}) {
        for (auto t:{SampleTrial::Normal,SampleTrial::LateState})
            @autoreleasepool { sampleTable(device,lib,count,t,trace,wire,true,true); }
        if (trace) for (auto t:{SampleTrial::BadState,SampleTrial::Missing})
            @autoreleasepool { sampleTable(device,lib,count,t,trace,wire,true,true); }
    }
    @autoreleasepool { sampleTable(device,lib,1,SampleTrial::LateState,trace,wire,true,true,true); }
    puts(trace ? "PASS 1x17, 17x17, 128x128 and sampler(15)+17, 7 PM4 dispatches, 4 late sampler IDs, 6 rejections" :
                 "PASS Apple GPU 1x17, 17x17, 128x128 and sampler(15)+17, 341 filtered results and guards");
    puts(trace ? "PASS 7 bindless filtered dispatches, two descriptor sets, 1 inline, 3 late states, 6 rejections" :
                 "PASS Apple GPU 33/128/129/1048576 textures, nearest and linear filtering, inline and late states, guards");
}

void pointerWriter(id<MTLDevice> device,id<MTLLibrary> lib,Trace *trace)
{
    auto storage=[device newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    auto src=[device newBufferWithLength:34*8 options:MTLResourceStorageModeShared];
    auto dst=[device newBufferWithLength:34*8 options:MTLResourceStorageModeShared];
    CHECK(storage && src && dst);
    auto in=static_cast<MTLGPUAddress *>(src.contents);
    auto out=static_cast<MTLGPUAddress *>(dst.contents);
    for (unsigned i=0;i<34;++i) in[i]=storage.gpuAddress+i*64;
    auto queue=[device newCommandQueue];
    for (NSString *name in @[@"movePointer",@"constantPointer"]) {
        NSError *error=nil;
        auto ps=[device newComputePipelineStateWithFunction:[lib newFunctionWithName:name] error:&error];
        CHECK(ps && !error);
        std::fill_n(out,34,UINT64_MAX);
        auto cmd=[queue commandBuffer];
        auto cs=[cmd computeCommandEncoder];
        [cs setComputePipelineState:ps];
        [cs setBuffer:src offset:8 atIndex:2];
        [cs setBuffer:dst offset:8 atIndex:4];
        [cs dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
        [cs endEncoding];
        if (trace) {
            trace->direct={src.gpuAddress+8,dst.gpuAddress+8};
            trace->samples.clear();
            trace->pointers.clear();
            trace->groupsX=trace->groupsY=1;
        }
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(cmd.status==MTLCommandBufferStatusCompleted);
        if (!trace) {
            for (unsigned i=1;i<=32;++i) CHECK(out[i]==in[33-i]);
            CHECK(out[0]==UINT64_MAX && out[33]==UINT64_MAX);
        }
    }
}

// A pointer to an array of individually encoded records. Row zero is
// deliberately skipped. Change the runtime extent while reusing the PSO.
void indexedRecords(id<MTLDevice> device,id<MTLLibrary> lib,Trace *trace,TimelineChannel *wire)
{
    struct Row { MTLResourceID tex,state; MTLGPUAddress addr; uint32_t flag,padding; };
    static_assert(sizeof(Row)==32);
    struct Matrix { MTLResourceID views[4]; uint32_t flag,pad; MTLResourceID states[2],finalView; };
    static_assert(sizeof(Matrix)==64 && offsetof(Matrix,states)==40);
    auto queue=[device newCommandQueue];
    auto d=[MTLSamplerDescriptor new];
    d.supportArgumentBuffers=YES;
    auto nearest=[device newSamplerStateWithDescriptor:d];
    d.minFilter=d.magFilter=MTLSamplerMinMagFilterLinear;
    auto linear=[device newSamplerStateWithDescriptor:d];
    auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
               width:32 height:16 mipmapped:NO];
    desc.storageMode=MTLStorageModeShared;
    desc.usage=MTLTextureUsageShaderRead;
    id<MTLTexture> views[2]{};
    for (unsigned j=0;j<2;++j) {
        views[j]=[device newTextureWithDescriptor:desc];
        CHECK(views[j]);
        if (!trace) {
            std::array<uint8_t,32*16*4> pixels{};
            pixels.fill(10+j);
            [views[j] replaceRegion:MTLRegionMake2D(0,0,32,16) mipmapLevel:0 withBytes:pixels.data() bytesPerRow:128];
        }
    }
    for (unsigned n:{33u,128u}) {
        NSError *error=nil;
        auto fn=[lib newFunctionWithName:n==33 ? @"wideDepth33" : @"wideDepth128"];
        auto pso=[device newComputePipelineStateWithFunction:fn error:&error];
        CHECK(fn && pso && !error);
        auto dd=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatDepth32Float
                     width:32 height:16 mipmapped:NO];
        dd.storageMode=MTLStorageModePrivate;
        dd.usage=MTLTextureUsageRenderTarget|MTLTextureUsageShaderRead;
        id<MTLTexture> planes[2]{};
        for (unsigned j=0;j<2;++j) {
            planes[j]=[device newTextureWithDescriptor:dd];
            CHECK(planes[j]);
        }
        for (unsigned trial=0;trial<(trace ? 6u : 2u);++trial) @autoreleasepool {
            const bool late=trial==1;
            const unsigned before=trace ? trace->launches : 0;
            auto cmd=[queue commandBuffer];
            auto table=[device newBufferWithLength:8*(n+1) options:MTLResourceStorageModeShared];
            auto out=[device newBufferWithLength:256+4*n+256 options:MTLResourceStorageModeShared];
            CHECK(table && out);
            auto *values=static_cast<float *>(out.contents);
            std::fill_n(values,n+128,-1.f);
            if (trace) {
                trace->samples.clear();
                trace->pointers.clear();
                trace->direct={table.gpuAddress,out.gpuAddress+256};
                trace->filters={false};
                trace->groupsX=trace->groupsY=1;
            } else for (unsigned j=0;j<2;++j) {
                auto pass=[MTLRenderPassDescriptor renderPassDescriptor];
                pass.depthAttachment.texture=planes[j];
                pass.depthAttachment.clearDepth=j ? .75 : .25;
                pass.depthAttachment.loadAction=MTLLoadActionClear;
                pass.depthAttachment.storeAction=MTLStoreActionStore;
                [[cmd renderCommandEncoderWithDescriptor:pass] endEncoding];
            }
            auto *ids=static_cast<MTLResourceID *>(table.contents);
            for (unsigned j=0;j<n;++j) {
                ids[j]=planes[j&1].gpuResourceID;
                if (trace) trace->samples.push_back(
                    [(xMetalTexture *)planes[(j&1)^unsigned(late && j==n-1)] backing]->gpuAddress());
            }
            ids[n]=nearest.gpuResourceID;
            if (late) {
                ids[n-1]={};
                const auto token=planes[n&1].gpuResourceID;
                auto upload=[device newBufferWithBytes:&token length:8 options:MTLResourceStorageModeShared];
                auto blit=[cmd blitCommandEncoder];
                [blit copyFromBuffer:upload sourceOffset:0 toBuffer:table destinationOffset:8*(n-1) size:8];
                [blit endEncoding];
            }
            if (trial==2) ids[n-1]=views[0].gpuResourceID;
            if (trial==3) ids[n-1]={};
            if (trial==4) ids[n]=planes[0].gpuResourceID;
            auto cs=[cmd computeCommandEncoder];
            [cs setComputePipelineState:pso];
            [cs setBuffer:table offset:0 atIndex:2];
            [cs setBuffer:out offset:256 atIndex:4];
            [cs useResource:planes[0] usage:MTLResourceUsageRead];
            if (trial!=5) [cs useResource:planes[1] usage:MTLResourceUsageRead];
            if (trial==2) [cs useResource:views[0] usage:MTLResourceUsageRead];
            [cs dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(n,1,1)];
            [cs endEncoding];
            [cmd commit]; [cmd waitUntilCompleted];
            if (trial<2 && cmd.error) NSLog(@"wideDepth%u %u %@",n,trial,cmd.error);
            CHECK(cmd.status==(trial<2 ? MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError));
            if (trace) CHECK(trace->launches==before+unsigned(trial<2));
            else {
                for (unsigned j=0;j<n;++j) CHECK(values[64+j]==(((j&1)^unsigned(late && j==n-1)) ? .75f : .25f));
                for (unsigned j=0;j<64;++j) CHECK(values[j]==-1.f && values[n+64+j]==-1.f);
            }
        }
    }
    puts(trace ? "PASS 33/128 depth views, 4 PM4 dispatches, 2 late copies and 8 bad bindings rejected" :
                 "PASS Apple GPU 322 private depth samples, 2 late copies and output guards");
    struct Scalar { MTLResourceID image,state; float gain; uint32_t guard; };
    static_assert(sizeof(Scalar)==24 && offsetof(Scalar,gain)==16);
    NSError *failure=nil;
    auto scalar=[device newComputePipelineStateWithFunction:[lib newFunctionWithName:@"sampleAndWriteScalar"] error:&failure];
    CHECK(queue && scalar && !failure && nearest && linear);
    for (unsigned n:{1u,17u,37u,128u,129u,33u,34u,35u,36u}) @autoreleasepool {
        const bool valid=n<=17 || n==37 || n==128;
        if (!trace && !valid) continue;
        const auto before=trace ? trace->launches : 0, copied=trace ? trace->copies : 0;
        auto cmd=[queue commandBuffer];
        auto table=[device newBufferWithLength:(n+1)*sizeof(Scalar) options:MTLResourceStorageModeShared];
        auto out=[device newBufferWithLength:256+4*n+256 options:MTLResourceStorageModeShared];
        CHECK(table && out);
        auto *data=static_cast<uint32_t *>(out.contents);
        std::fill_n(data,128+n,UINT32_MAX);
        auto *rows=static_cast<Scalar *>(table.contents)+1;
        std::memset(table.contents,0xa5,sizeof(Scalar));
        if (trace) {
            trace->samples.clear(); trace->filters.clear(); trace->pointers.clear();
            trace->direct={table.gpuAddress+sizeof(Scalar),out.gpuAddress+256};
            trace->groupsX=trace->groupsY=1;
        }
        for (unsigned j=0;j<n;++j) {
            rows[j]={views[j&1].gpuResourceID,(j&1 ? linear : nearest).gpuResourceID,-1.f,UINT32_MAX};
            if (trace) {
                trace->samples.push_back([(xMetalTexture *)views[j&1] backing]->gpuAddress());
                if (n>16) trace->filters.push_back(j&1);
            }
        }
        if (n==33) rows[n-1].image={};
        if (n==34) rows[n-1].state={};
        if (n==37) {
            auto src=[device newBufferWithBytes:rows+1 length:16 options:MTLResourceStorageModeShared];
            rows[1].image=rows[1].state={};
            auto blit=[cmd blitCommandEncoder];
            [blit copyFromBuffer:src sourceOffset:0 toBuffer:table destinationOffset:2*sizeof(Scalar) size:16];
            [blit endEncoding];
        }
        auto cs=[cmd computeCommandEncoder];
        [cs setComputePipelineState:scalar];
        [cs setBuffer:table offset:sizeof(Scalar) atIndex:2];
        [cs setBuffer:n==36 ? table : out offset:n==36 ? sizeof(Scalar) : 256 atIndex:4];
        [cs useResource:views[0] usage:MTLResourceUsageRead];
        if (n!=35) [cs useResource:views[1] usage:MTLResourceUsageRead];
        [cs dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(n,1,1)];
        [cs endEncoding];
        [cmd commit]; [cmd waitUntilCompleted];
        if ((cmd.status==MTLCommandBufferStatusCompleted)!=valid) NSLog(@"scalar row %u %@",n,cmd.error);
        CHECK(cmd.status==(valid ? MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError));
        if (trace) {
            CHECK(trace->launches==before+unsigned(valid) && trace->copies==copied+unsigned(n==37));
            trace->filters.clear();
        } else {
            for (unsigned j=0;j<n;++j) {
                const auto &row=rows[j];
                CHECK(row.image._impl==views[j&1].gpuResourceID._impl &&
                      row.state._impl==(j&1 ? linear : nearest).gpuResourceID._impl);
                CHECK(data[64+j]==10+(j&1) && std::abs(row.gain*255.f-data[64+j])<.01f && row.guard==UINT32_MAX);
            }
            for (unsigned j=0;j<sizeof(Scalar);++j) CHECK(static_cast<uint8_t *>(table.contents)[j]==0xa5);
            for (unsigned j=0;j<64;++j) CHECK(data[j]==UINT32_MAX && data[64+n+j]==UINT32_MAX);
        }
    }
    puts(trace ? "PASS scalar row stores, 4 PM4 dispatches, 1 late ID pair and 5 binding rejections" :
                 "PASS Apple 183 scalar row stores, output values, both IDs and all guards");
    for (NSString *name in @[@"consumeRow",@"consumeDeviceRow",@"matrix",@"rowPointers",@"sampleAndAssign"]) {
        const bool matrix=[name isEqualToString:@"matrix"], pointer=[name isEqualToString:@"rowPointers"];
        const bool writer=[name isEqualToString:@"sampleAndAssign"];
        const size_t stride=matrix ? sizeof(Matrix) : writer ? 16 : sizeof(Row);
        NSError *err=nil;
        auto ps=[device newComputePipelineStateWithFunction:[lib newFunctionWithName:name] error:&err];
        CHECK(queue && ps && !err && linear && nearest);
        const std::vector<unsigned> counts=writer ? std::vector<unsigned>{1,17,37,128,129,33,34,35} :
            pointer ? std::vector<unsigned>{1,2,17,37,128,129,33,34,35,38,39,40,41,42} :
            matrix ? std::vector<unsigned>{1,17,25,17,26,21,22,23} :
                                                  std::vector<unsigned>{1,17,32,128,17,129,33,34,35};
        for (unsigned n:counts) @autoreleasepool {
            const bool valid=matrix ? (n<=17 || n==25) : (n<=32 || n==128 || ((pointer || writer) && n==37));
            if (!trace && !valid) continue;
            const auto before=trace ? trace->launches : 0;
            auto table=[device newBufferWithLength:(n+1)*stride options:MTLResourceStorageModeShared];
            auto out=[device newBufferWithLength:256+n*4+256 options:MTLResourceStorageModeShared];
            CHECK(table && out);
            auto rows=static_cast<Row *>(table.contents)+1;
            auto materials=static_cast<Matrix *>(table.contents)+1;
            std::memset(table.contents,0,stride);
            auto data=static_cast<uint32_t *>(out.contents);
            std::fill_n(data,n+128,UINT32_MAX);
            if (trace) {
                trace->samples.clear(); trace->filters.clear(); trace->pointers.clear();
                trace->direct={table.gpuAddress+stride,out.gpuAddress+256};
                trace->groupsX=trace->groupsY=1;
            }
            auto cmd=[queue commandBuffer];
            id<MTLBuffer> copy=nil;
            auto *pairs=static_cast<MTLResourceID *>(table.contents)+2;
            if (writer) {
                copy=[device newBufferWithLength:(n+2)*stride options:MTLResourceStorageModeShared];
                CHECK(copy);
                std::memset(copy.contents,0,copy.length);
                if (trace) trace->direct.insert(trace->direct.begin()+1,copy.gpuAddress+stride);
                for (unsigned j=0;j<n;++j) {
                    pairs[j*2]=views[j&1].gpuResourceID;
                    pairs[j*2+1]=(j&1 ? linear : nearest).gpuResourceID;
                    if (trace) {
                        trace->samples.push_back([(xMetalTexture *)views[j&1] backing]->gpuAddress());
                        if (n>16) trace->filters.push_back(j&1);
                    }
                }
                if (n==33) pairs[2*n-2]={};
                if (n==34) pairs[2*n-1]={};
                if (n==37) {
                    auto data=[device newBufferWithBytes:pairs+2 length:16 options:MTLResourceStorageModeShared];
                    pairs[2]=pairs[3]={};
                    auto blit=[cmd blitCommandEncoder];
                    [blit copyFromBuffer:data sourceOffset:0 toBuffer:table destinationOffset:2*stride size:16];
                    [blit endEncoding];
                }
            } else if (matrix) {
                for (unsigned j=0;j<n;++j) {
                    auto &m=materials[j];
                    for (unsigned k=0;k<4;++k) m.views[k]=views[((j/2)+k)&1].gpuResourceID;
                    m.flag=100+j; m.pad=0;
                    m.states[0]=(j&1 ? linear : nearest).gpuResourceID;
                    m.states[1]=(j&1 ? nearest : linear).gpuResourceID;
                    m.finalView=views[j&1].gpuResourceID;
                }
                if (n==21) materials[n-1].views[3]={};
                if (n==22) materials[n-1].states[1]={};
                if (trace) {
                    for (unsigned k=0;k<5;++k) for (unsigned j=0;j<n;++j)
                        trace->samples.push_back([(xMetalTexture *)views[(k<4 ? j/2+k : j)&1] backing]->gpuAddress());
                    if (n>8) for (unsigned k=0;k<2;++k) for (unsigned j=0;j<n;++j)
                        trace->filters.push_back((j+k)&1);
                }
            } else for (unsigned j=0;j<n;++j) {
                rows[j]={views[j&1].gpuResourceID,(j&1 ? linear : nearest).gpuResourceID,0,100+j,0};
                if (trace) {
                    trace->samples.push_back([(xMetalTexture *)views[j&1] backing]->gpuAddress());
                    if (n>16) trace->filters.push_back(j&1);
                }
            }
            if (!writer && n==33) rows[n-1].tex={};
            if (!writer && n==34) rows[n-1].state={};
            id<MTLBuffer> values=nil;
            if (pointer) {
                values=[device newBufferWithLength:1024 options:MTLResourceStorageModeShared];
                CHECK(values);
                if (trace && n>1) trace->pointers.emplace_back();
                for (unsigned j=0;j<n;++j) {
                    const uint32_t offset=4*(j+2);
                    rows[j].addr=values.gpuAddress+offset;
                    static_cast<uint32_t *>(values.contents)[j+2]=j*7+53;
                    if (trace && n>1) trace->pointers.front().push_back({rows[j].addr,1024-offset,0});
                    if (trace && n==1) trace->direct.push_back(rows[j].addr);
                }
                if (n==37 || n==42) {
                    // Resource IDs on both sides of the pointer stay intact.
                    const uint64_t word=n==42 ? 0 : rows[n-1].addr;
                    if (n==37) rows[n-1].addr=0;
                    auto src=[device newBufferWithBytes:&word length:8 options:MTLResourceStorageModeShared];
                    auto blit=[cmd blitCommandEncoder];
                    [blit copyFromBuffer:src sourceOffset:0 toBuffer:table
                        destinationOffset:n*stride+offsetof(Row,addr) size:8];
                    [blit endEncoding];
                }
                if (n==38) rows[n-1].addr+=2;
                if (n==39) rows[n-1].addr=values.gpuAddress+values.length;
            }
            auto cs=[cmd computeCommandEncoder];
            [cs setComputePipelineState:ps];
            if (writer) [cs setBuffer:copy offset:stride atIndex:3];
            if (pointer && n!=40) [cs useResource:values usage:n==41 ? MTLResourceUsageWrite : MTLResourceUsageRead];
            [cs setBuffer:table offset:stride atIndex:2];
            [cs setBuffer:out offset:256 atIndex:4];
            [cs useResource:views[0] usage:MTLResourceUsageRead];
            if (n!=(matrix ? 23u : 35u)) [cs useResource:views[1] usage:MTLResourceUsageRead];
            [cs dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(n,1,1)];
            [cs endEncoding];
            [cmd commit]; [cmd waitUntilCompleted];
            if (valid && cmd.error) NSLog(@"%@ %u %@",name,n,cmd.error);
            CHECK(cmd.status==(valid ? MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError));
            if (trace) {
                CHECK(wire && trace->launches==before+unsigned(valid));
                trace->filters.clear();
            } else {
                if (writer) {
                    auto *result=static_cast<const MTLResourceID *>(copy.contents)+2;
                    for (unsigned j=0;j<n;++j) {
                        CHECK(data[64+j]==10+(j&1));
                        CHECK(!std::memcmp(result+j*2,pairs+2*(j&1),16));
                    }
                    for (unsigned j=0;j<2;++j) CHECK(!(result-2)[j]._impl && !result[2*n+j]._impl);
                } else for (unsigned j=0;j<n;++j) CHECK(data[64+j]==110+j+(j&1)+
                    (matrix ? 10+((j/2+j)&1) : pointer ? 53+7*j : 0));
                for (unsigned j=0;j<64;++j) CHECK(data[j]==UINT32_MAX && data[64+n+j]==UINT32_MAX);
            }
        }
    }
    puts(trace ? "PASS indexed descriptors in 23 variable-length PM4 dispatches including strided pointers and sampled table copies, 25 bad table rejections" :
                 "PASS Apple GPU 818 indexed records, dynamic rows and columns, device and constant arrays, 185 strided pointers, 183 sampled table copies and guards");
}

void authored(id<MTLDevice> device,id<MTLLibrary> lib,bool whole,Trial trial,
              Trace *trace,TimelineChannel *wire,bool constantSource=false)
{
    struct Row { MTLResourceID tex,state; MTLGPUAddress address; uint32_t flag,padding; };
    static_assert(sizeof(Row)==32);
    const bool valid=trial==Normal;
    const auto before=wire ? wire->snapshot().submissions : 0;
    const auto launches=trace ? trace->launches : 0;
    auto state=[&](NSString *entry) {
        NSError *error=nil;
        auto ps=[device newComputePipelineStateWithFunction:[lib newFunctionWithName:entry] error:&error];
        if (error) NSLog(@"%@ %@",entry,error);
        CHECK(ps && !error);
        return ps;
    };
    auto write=state(whole ? @"copyTable" : constantSource ? @"constantAuthorTable" : @"authorTable");
    auto read=state(whole ? @"readDeviceTable" : @"readTable");
    auto buffer=[&](NSUInteger n) {return [device newBufferWithLength:n options:MTLResourceStorageModeShared];};
    auto a=buffer(34*sizeof(Row)),b=buffer(34*sizeof(Row)),out=buffer(34*256);
    CHECK(a && b && out);
    auto src=static_cast<Row *>(a.contents)+1,dst=static_cast<Row *>(b.contents)+1;
    auto values=static_cast<uint32_t *>(out.contents);
    std::fill_n(values,34*64,UINT32_MAX);
    std::memset(b.contents,0,34*sizeof(Row));
    auto sampler=[MTLSamplerDescriptor new];
    sampler.supportArgumentBuffers=YES;
    auto first=[device newSamplerStateWithDescriptor:sampler];
    sampler.minFilter=sampler.magFilter=MTLSamplerMinMagFilterLinear;
    auto last=[device newSamplerStateWithDescriptor:sampler];
    CHECK(first && last);
    auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
              width:32 height:16 mipmapped:NO];
    desc.storageMode=MTLStorageModeShared;
    desc.usage=MTLTextureUsageShaderRead;
    id<MTLTexture> textures[2]{};
    for (unsigned j=0;j<2;++j) {
        textures[j]=[device newTextureWithDescriptor:desc];
        CHECK(textures[j]);
        if (!trace) {
            std::array<uint8_t,32*16*4> pixels{};
            pixels.fill(10+j);
            [textures[j] replaceRegion:MTLRegionMake2D(0,0,32,16) mipmapLevel:0 withBytes:pixels.data() bytesPerRow:128];
        }
    }
    for (unsigned i=0;i<32;++i)
        src[i]={textures[i%2].gpuResourceID,(i%2 ? last : first).gpuResourceID,
                out.gpuAddress+(i+1)*256,100+i,0};
    // The consumer binds only the last record. Neither its descriptor ID
    // nor its target address exists when the dispatch is recorded.
    const unsigned index=whole ? 0 : 31;
    if (trial==InvalidAddress) src[index].address=0;
    auto queue=[device newCommandQueue];
    auto cmd=[queue commandBuffer];
    auto cs=[cmd computeCommandEncoder];
    [cs setComputePipelineState:write];
    [cs setBuffer:a offset:sizeof(Row) atIndex:2];
    [cs setBuffer:b offset:sizeof(Row) atIndex:4];
    [cs dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
    [cs endEncoding];
    cs=[cmd computeCommandEncoder];
    [cs setComputePipelineState:read];
    [cs setBuffer:b offset:32*sizeof(Row) atIndex:1];
    if (trial!=MissingRead) [cs useResource:textures[0] usage:MTLResourceUsageRead];
    if (trial!=MissingWrite) [cs useResource:out usage:MTLResourceUsageRead|MTLResourceUsageWrite];
    [cs dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
    [cs endEncoding];
    decltype(wire->inspect) saved;
    if (wire) {
        saved=wire->inspect;
        trace->direct={a.gpuAddress+sizeof(Row),b.gpuAddress+sizeof(Row)};
        trace->samples.clear();
        trace->pointers.clear();
        trace->groupsX=trace->groupsY=1;
        const auto tex=[(xMetalTexture *)textures[0] backing]->gpuAddress();
        wire->inspect=[&,tex](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
            saved(host,ib);
            if (trace->launches!=launches+1) return;
            // The host transport has no IR3 executor. Publish a reference
            // row only at retirement, after checking the producer PM4.
            CHECK(host.events.submissions==before+1);
            dst[31]=src[index];
            dst[31].tex=src[0].tex;
            trace->direct={b.gpuAddress+32*sizeof(Row),src[index].address};
            trace->samples={tex};
        };
    }
    [cmd commit];
    [cmd waitUntilCompleted];
    if (wire) wire->inspect=saved;
    if (valid && cmd.error) NSLog(@"GPU table writer %@",cmd.error);
    CHECK(cmd.status==(valid ? MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError));
    if (wire) {
        CHECK(trace->launches==launches+1+unsigned(valid));
        CHECK(wire->snapshot().submissions==before+1+unsigned(valid));
    } else {
        for (unsigned i=0;i<32;++i) {
            const auto &row=src[whole ? 31-i : i];
            CHECK(!std::memcmp(&dst[i].tex,&src[31-i].tex,8) && !std::memcmp(&dst[i].state,&row.state,8));
            CHECK(dst[i].address==row.address && dst[i].flag==(whole ? row.flag : i));
        }
        Row zero{};
        CHECK(!std::memcmp(dst-1,&zero,sizeof(Row)) && !std::memcmp(dst+32,&zero,sizeof(Row)));
        for (unsigned i=0;i<34*64;++i) {
            bool written=i/64==index+1 && i%64<32;
            CHECK(values[i]==(written ? (whole ? 110u : 41u) : UINT32_MAX));
        }
    }
}

// All 32 UAVs are images. The read-only parent is still needed for residency
// and ordering even though the shader has no SSBO binding for it.
void fullStorage(id<MTLDevice> device,id<MTLLibrary> lib,bool copy,Trial trial,
                 Trace *trace,TimelineChannel *wire)
{
    const auto before=wire ? wire->snapshot().submissions : 0;
    const auto launches=trace ? trace->launches : 0;
    const unsigned sources=copy ? 32 : 0, count=sources+32;
    const bool valid=trial==Normal || trial==LateCopy;
    const bool late=trial==LateCopy || trial==LateParent;
    NSError *error=nil;
    auto fn=[lib newFunctionWithName:copy ? @"fullStorageCopy" : @"storageOverflow"];
    auto ps=[device newComputePipelineStateWithFunction:fn error:&error];
    auto queue=[device newCommandQueue];
    const unsigned size=16+count*8;
    auto root=[device newBufferWithLength:trial==ShortLeaf ? size-8 : size options:MTLResourceStorageModeShared];
    CHECK(fn && ps && queue && root && !error);
    auto *tokens=static_cast<MTLResourceID *>(root.contents)+2;
    if (trace) {
        trace->direct.clear();
        trace->pointers.clear();
        trace->samples.clear();
        trace->groupsX=trace->groupsY=1;
    }
    auto cmd=[queue commandBuffer];
    id<MTLTexture> textures[64]{};
    auto region=MTLRegionMake2D(0,0,32,16);
    std::array<uint8_t,32*16*4> pixels{};
    for (unsigned i=0;i<count;++i) {
        const bool write=i>=sources;
        auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                                                          width:32 height:16 mipmapped:NO];
        desc.storageMode=MTLStorageModeShared;
        desc.usage=write ? MTLTextureUsageShaderWrite : MTLTextureUsageShaderRead;
        if (write && copy) desc.usage|=MTLTextureUsageShaderRead;
        auto tex=textures[i]=[device newTextureWithDescriptor:desc];
        CHECK(tex);
        if (i+1<count || trial!=ShortLeaf) tokens[i]=tex.gpuResourceID;
        if (trace) {
            auto *backing=[(xMetalTexture *)tex backing];
            CHECK(backing);
            (write ? trace->direct : trace->samples).push_back(backing->gpuAddress());
        } else {
            pixels.fill(write ? 3 : 20+i);
            [tex replaceRegion:region mipmapLevel:0 withBytes:pixels.data() bytesPerRow:128];
        }
    }
    if (trial==Overlap) tokens[count-1]=tokens[count-2];
    if (trial==InvalidAddress) tokens[count-1]={};
    if (late) {
        auto producer=[device newBufferWithLength:8 options:MTLResourceStorageModeShared];
        CHECK(producer);
        if (trial==LateCopy) {
            std::memcpy(producer.contents,tokens+count-1,8);
            tokens[count-1]={};
        } else std::memset(producer.contents,0,8);
        auto blit=[cmd blitCommandEncoder];
        // The complete ID can be forwarded. Corrupting only its low word
        // requires a split, retirement and rejection of the changed ID.
        [blit copyFromBuffer:producer sourceOffset:0 toBuffer:root destinationOffset:size-8
                        size:trial==LateCopy ? 8 : 4];
        [blit endEncoding];
    }
    auto cs=[cmd computeCommandEncoder];
    [cs setComputePipelineState:ps];
    [cs setBuffer:root offset:16 atIndex:1];
    for (unsigned i=0;i<count;++i) {
        MTLResourceUsage usage=i>=sources ? MTLResourceUsageWrite : MTLResourceUsageRead;
        if (i>=sources && copy && (trial!=WrongUsage || i+1<count)) usage|=MTLResourceUsageRead;
        if ((trial!=MissingRead || i+1!=sources) && (trial!=MissingWrite || i+1!=count))
            [cs useResource:textures[i] usage:usage];
    }
    [cs dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
    [cs endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    if ((cmd.status==MTLCommandBufferStatusCompleted)!=valid)
        NSLog(@"%@ trial %u %@",fn.name,unsigned(trial),cmd.error);
    CHECK(cmd.status==(valid ? MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError));
    if (trace) {
        CHECK(trace->launches==launches+unsigned(valid));
        CHECK(wire->snapshot().submissions==before+unsigned(valid)+unsigned(late));
        if (valid) CHECK(((trace->regs.at(0xa9bb)>>22)&127)==32);
    } else for (unsigned i=0;i<32;++i) {
        [textures[sources+i] getBytes:pixels.data() bytesPerRow:128 fromRegion:region mipmapLevel:0];
        for (unsigned j=0;j<pixels.size();++j)
            CHECK(pixels[j]==(j<4 ? (copy ? 54-i : 0u) : 3u));
    }
}

void filterMix(id<MTLDevice> device,id<MTLLibrary> lib,Trial trial,Trace *trace,TimelineChannel *wire)
{
    const auto before=wire ? wire->snapshot().submissions : 0;
    const auto launches=trace ? trace->launches : 0, copies=trace ? trace->copies : 0;
    const bool late=trial==LateCopy, valid=trial==Normal || late;
    NSError *error=nil;
    auto fn=[lib newFunctionWithName:@"bindlessFilterMix"];
    auto pipeline=[device newComputePipelineStateWithFunction:fn error:&error];
    auto queue=[device newCommandQueue];
    auto cmd=[queue commandBuffer];
    auto buffer=[&](unsigned bytes) { return [device newBufferWithLength:bytes options:MTLResourceStorageModeShared]; };
    auto root=buffer(16+138*8), indices=buffer(16+32*4), dst=buffer(34*16);
    CHECK(fn && pipeline && queue && cmd && root && indices && dst && !error);
    auto *words=static_cast<uint64_t *>(root.contents)+2;
    auto *values=static_cast<float *>(dst.contents);
    std::fill_n(values,34*4,-1.f);
    auto state=[MTLSamplerDescriptor new];
    auto direct=[device newSamplerStateWithDescriptor:state];
    state.supportArgumentBuffers=YES;
    __attribute__((objc_precise_lifetime)) id<MTLSamplerState> nearest=[device newSamplerStateWithDescriptor:state];
    state.minFilter=state.magFilter=MTLSamplerMinMagFilterLinear;
    __attribute__((objc_precise_lifetime)) id<MTLSamplerState> linear=[device newSamplerStateWithDescriptor:state];
    CHECK(direct && nearest && linear);
    for (unsigned i=0;i<32;++i) static_cast<uint32_t *>(indices.contents)[4+i]=63-i;
    words[65]=indices.gpuAddress+16;
    words[66]=nearest.gpuResourceID._impl;
    words[67]=linear.gpuResourceID._impl;
    words[68]=1;
    if (trace) {
        trace->groupsX=trace->groupsY=1;
        trace->direct={root.gpuAddress+16,dst.gpuAddress+16,words[65]};
        trace->pointers.clear();
        trace->samples.clear();
        trace->filters={false,false,true};
    }
    id<MTLTexture> textures[135]{};
    auto d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
             width:32 height:16 mipmapped:NO];
    d.storageMode=MTLStorageModeShared;
    d.usage=MTLTextureUsageShaderRead;
    const auto region=MTLRegionMake2D(0,0,32,16);
    std::array<uint8_t,32*16*4> pixels{};
    for (unsigned i=0;i<135;++i) {
        const bool target=i==134;
        if (target) d.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite;
        auto tex=textures[i]=[device newTextureWithDescriptor:d];
        CHECK(tex);
        if (i) words[i<=65 ? i-1 : i<=132 ? i+3 : target ? 136 : 137]=tex.gpuResourceID._impl;
        if (trace) {
            auto *bo=[(xMetalTexture *)tex backing];
            CHECK(bo);
            (target ? trace->direct : trace->samples).push_back(bo->gpuAddress());
        } else {
            pixels.fill(target ? 1 : 0);
            if (!target) std::fill_n(pixels.data()+4,4,i ? i : 12);
            [tex replaceRegion:region mipmapLevel:0 withBytes:pixels.data() bytesPerRow:128];
        }
    }
    if (trial==InvalidAddress) words[67]=words[137];
    if (trial==Overlap) words[137]=words[136];
    if (trial==Misaligned) ++words[65];
    if (late) {
        auto upload=[device newBufferWithBytes:words+137 length:8 options:MTLResourceStorageModeShared];
        CHECK(upload);
        words[137]=0;
        auto blit=[cmd blitCommandEncoder];
        [blit copyFromBuffer:upload sourceOffset:0 toBuffer:root destinationOffset:16+137*8 size:8];
        [blit endEncoding];
    }
    auto cs=[cmd computeCommandEncoder];
    [cs setComputePipelineState:pipeline];
    [cs setBuffer:root offset:16 atIndex:1];
    [cs setBuffer:dst offset:16 atIndex:2];
    if (trial!=MissingRow) [cs useResource:indices usage:MTLResourceUsageRead];
    if (trial!=ShortLeaf) [cs setTexture:textures[0] atIndex:127];
    [cs setSamplerState:direct atIndex:3];
    for (unsigned i=1;i<=133;++i)
        if (i!=133 || trial!=MissingRead) [cs useResource:textures[i] usage:MTLResourceUsageRead];
    if (trial!=MissingWrite) [cs useResource:textures[134] usage:MTLResourceUsageRead|MTLResourceUsageWrite];
    [cs dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(32,1,1)];
    [cs endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    if (valid && cmd.error) NSLog(@"bindlessFilterMix %@",cmd.error);
    CHECK(cmd.status==(valid ? MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError));
    if (trace) {
        trace->filters.clear();
        CHECK(trace->launches==launches+unsigned(valid) && trace->copies==copies+unsigned(late));
        CHECK(wire->snapshot().submissions==before+unsigned(valid)+unsigned(late));
    } else {
        [textures[134] getBytes:pixels.data() bytesPerRow:128 fromRegion:region mipmapLevel:0];
        for (unsigned i=0;i<32;++i) for (unsigned j=0;j<4;++j) {
            const auto expected=139.f+float(65-i)*((i&1) ? 0.5f : 1.f);
            CHECK(std::abs(values[(i+1)*4+j]*255.f-expected)<0.6f);
            CHECK(pixels[4*i+j]==133-i);
        }
        for (unsigned i=128;i<pixels.size();++i) CHECK(pixels[i]==1);
        for (unsigned j=0;j<4;++j) CHECK(values[j]==-1.f && values[33*4+j]==-1.f);
    }
}

void filterTyped(id<MTLDevice> device,id<MTLLibrary> lib,Trial trial,Trace *trace,TimelineChannel *wire)
{
    const auto before=wire ? wire->snapshot().submissions : 0;
    const auto launches=trace ? trace->launches : 0, records=trace ? trace->records : 0;
    NSError *error=nil;
    auto fn=[lib newFunctionWithName:@"bindlessFilterTyped"];
    auto pipeline=[device newComputePipelineStateWithFunction:fn error:&error];
    auto queue=[device newCommandQueue];
    auto cmd=[queue commandBuffer];
    auto buffer=[&](unsigned bytes) { return [device newBufferWithLength:bytes options:MTLResourceStorageModeShared]; };
    auto first=buffer(99*8), second=buffer(68*8);
    CHECK(fn && pipeline && queue && cmd && first && second && !error);
    auto *a=static_cast<uint64_t *>(first.contents), *b=static_cast<uint64_t *>(second.contents);
    auto state=[MTLSamplerDescriptor new];
    state.supportArgumentBuffers=YES;
    __attribute__((objc_precise_lifetime)) id<MTLSamplerState> nearest=[device newSamplerStateWithDescriptor:state];
    state.minFilter=state.magFilter=MTLSamplerMinMagFilterLinear;
    __attribute__((objc_precise_lifetime)) id<MTLSamplerState> linear=[device newSamplerStateWithDescriptor:state];
    CHECK(nearest && linear);
    a[97]=nearest.gpuResourceID._impl;
    a[98]=linear.gpuResourceID._impl;
    if (trace) {
        trace->groupsX=trace->groupsY=1;
        trace->direct={first.gpuAddress,second.gpuAddress};
        trace->pointers.assign(1,{});
        trace->samples.clear();
        trace->filters={false,true};
    }
    auto cs=[cmd computeCommandEncoder];
    [cs setComputePipelineState:pipeline];
    [cs setBuffer:first offset:0 atIndex:1];
    [cs setBuffer:second offset:0 atIndex:2];
    id<MTLBuffer> outputs[33]{};
    for (unsigned i=0;i<33;++i) {
        auto out=outputs[i]=buffer(48);
        CHECK(out);
        std::fill_n(static_cast<float *>(out.contents),12,-1.f);
        a[64+i]=out.gpuAddress+16;
        if (trace) trace->pointers.front().push_back({a[64+i],32,0});
        if (i!=32 || trial!=MissingWrite) [cs useResource:out usage:MTLResourceUsageWrite];
    }
    if (trial==Overlap) a[96]=a[95];
    constexpr unsigned side=16;
    id<MTLTexture> tex[6]{};
    for (unsigned k=0;k<6;++k) {
        auto d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                 width:side height:side mipmapped:NO];
        d.storageMode=MTLStorageModeShared;
        d.usage=MTLTextureUsageShaderRead;
        if (k<2) { d.textureType=MTLTextureType2DArray; d.arrayLength=2; }
        else if (k<4) { d.textureType=MTLTextureType3D; d.depth=2; }
        else d.textureType=MTLTextureTypeCube;
        auto t=tex[k]=[device newTextureWithDescriptor:d];
        CHECK(t);
        if (!trace) for (unsigned z=0;z<(k<4 ? 2u : 6u);++z) {
            const bool volume=k==2 || k==3;
            std::array<uint8_t,side*side*4> pixels{};
            pixels.fill(10*(k+1)+z);
            [t replaceRegion:MTLRegionMake3D(0,0,volume ? z : 0,side,side,1) mipmapLevel:0 slice:volume ? 0 : z
                   withBytes:pixels.data() bytesPerRow:side*4 bytesPerImage:pixels.size()];
        }
        [cs useResource:t usage:MTLResourceUsageRead];
    }
    for (unsigned i=0;i<132;++i) {
        auto t=tex[(i<64 ? 0 : i<130 ? 2 : 4)+(i&1)];
        (i<64 ? a[i] : b[i-64])=t.gpuResourceID._impl;
        if (trace) trace->samples.push_back([(xMetalTexture *)t backing]->gpuAddress());
    }
    // A previously validated texture ID must still match the new field.
    if (trial==WrongUsage) b[67]=a[0];
    [cs dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(33,1,1)];
    [cs endEncoding];
    [cmd commit];
    [cmd waitUntilCompleted];
    const bool valid=trial==Normal;
    if (valid && cmd.error) NSLog(@"bindlessFilterTyped %@",cmd.error);
    CHECK(cmd.status==(valid ? MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError));
    if (trace) {
        trace->filters.clear();
        CHECK(trace->launches==launches+unsigned(valid) && trace->records==records+33*unsigned(valid));
        CHECK(wire->snapshot().submissions==before+unsigned(valid));
    } else for (unsigned i=0;i<33;++i) for (unsigned j=0;j<12;++j) {
        const auto v=static_cast<float *>(outputs[i].contents)[j];
        if (j<4 || j>=8) CHECK(v==-1.f);
        else CHECK(std::abs(v*255.f-((i&1) ? 102.f : 111.f))<0.4f);
    }
}

void suite(id<MTLDevice> device,NSString *path,Trace *trace,TimelineChannel *wire)
{
    NSError *error=nil;
    auto lib=[device newLibraryWithURL:[NSURL fileURLWithPath:path] error:&error];
    CHECK(lib && !error);
    for (Trial trial:{Normal,LateCopy}) @autoreleasepool {
        run(device,lib,@"wideCopy",1,48,trial,trace,wire);
        run(device,lib,@"wideLarge",1,257,trial,trace,wire);
        run(device,lib,@"wideRead",1,40,trial,trace,wire);
        run(device,lib,@"wideInPlace",1,64,trial,trace,wire);
        run(device,lib,@"wideSum",5,3,trial,trace,wire);
        run(device,lib,@"wideProduct",2,17,trial,trace,wire);
    }
    for (unsigned n:{4096u,4097u}) largeRead(device,lib,n,trace,wire);
    for (NSString *name in @[@"tableCube",@"tableLayers",@"tableVolume",@"tableUint",@"tableDepth"]) @autoreleasepool {
        views(device,lib,name,trace,wire,false);
        if (trace) views(device,lib,name,trace,wire,true);
    }
    if (!trace) {
        for (NSString *name in @[@"wideSlot32",@"wideStaticRow",@"wideSlot33",@"wideDynamicRows"])
            @autoreleasepool { nestedLeaf(device,lib,name,Normal,trace,wire); }
        for (Trial t:{Normal,LateCopy,LateParent}) @autoreleasepool { copyRows(device,lib,t,trace,wire); }
        for (bool sample:{true,false}) @autoreleasepool { manyTextures(device,lib,sample,Normal,trace,wire); }
        largeRead(device,lib,31,trace,wire);
        mixed(device,lib,Normal,trace,wire);
        for (bool whole:{false,true}) authored(device,lib,whole,Normal,trace,wire);
        sampleTables(device,lib,trace,wire);
        for (Trial t:{Normal,LateCopy}) @autoreleasepool { filterMix(device,lib,t,trace,wire); }
        filterTyped(device,lib,Normal,trace,wire);
        puts("PASS Apple GPU 2 tables with 132 layered, volume and cube views, writes via 33 pointers and guards");
        puts("PASS Apple GPU mixed descriptor table, 134 views, direct slot 127, late tail, indices, constants and read/write image");
        for (bool copy:{false,true}) for (Trial t:{Normal,LateCopy})
            @autoreleasepool { fullStorage(device,lib,copy,t,trace,wire); }
        puts("PASS Apple GPU 32 storage views with or without 32 reads, 128 outputs, 2 late copies and guards");
        indexedRecords(device,lib,trace,wire);
        pointerWriter(device,lib,trace);
        authored(device,lib,false,Normal,trace,wire,true);
        puts("PASS Apple GPU 64 pointer copies and 96 mixed table rows, device and constant sources, dependent reads and guards");
        puts("PASS Apple GPU direct and table textures, samplers, R8 and RGBA8 outputs and guards");
        puts("PASS Apple GPU 21 wide buffer and 7 typed texture dispatches, checked values and guards");
        return;
    }
    for (Trial trial:{MissingRead,MissingWrite,WrongUsage,InvalidAddress,Misaligned,ShortLeaf,Overlap,ReadWriteOverlap})
        @autoreleasepool { run(device,lib,@"wideCopy",1,48,trial,trace,wire); }
    for (Trial trial:{MissingRead,MissingRow,ShortRow})
        @autoreleasepool { run(device,lib,@"wideProduct",2,17,trial,trace,wire); }
    run(device,lib,@"wideInPlace",1,64,WrongReadModifyWrite,trace,wire);
    run(device,lib,@"wideInPlace",1,64,RepeatedWritable,trace,wire);
    CHECK(trace->launches==19 && trace->records==9817 && trace->copies==6);
    puts("PASS 19 xMetal launches, 9817 immutable pointer records, 5 typed texture arrays, 6 late copies, 18 rejected bindings");
    wire->host.allowPrivateBuffers=true;
    largeRead(device,lib,4097,trace,wire,true);
    CHECK(trace->launches==20 && trace->records==13914 && trace->copies==8);
    puts("PASS private table, 4097 records, one upload, one readback, one dispatch");
    for (Trial t:{Normal,MissingRead,MissingWrite,PublicSlot31})
        nestedLeaf(device,lib,@"wideSlot32",t,trace,wire);
    for (Trial t:{Normal,MissingRow,Misaligned})
        nestedLeaf(device,lib,@"wideStaticRow",t,trace,wire);
    CHECK(trace->launches==22 && trace->records==13978 && trace->copies==8);
    puts("PASS 32 internal slots and static row 63, 64 pointer records, 5 rejected bindings");
    for (NSString *name in @[@"wideSlot33",@"wideDynamicRows"])
        @autoreleasepool { nestedLeaf(device,lib,name,Normal,trace,wire); }
    for (Trial t:{Normal,LateCopy,LateParent,MissingRead,MissingWrite,MissingRow,Misaligned,ShortRow,
                  InvalidAddress,ParentOverlap})
        @autoreleasepool { copyRows(device,lib,t,trace,wire); }
    CHECK(trace->launches==27 && trace->records==15830 && trace->copies==10);
    puts("PASS packed dynamic rows, 5 launches, 1852 records, 2 late copies, 7 rejected bindings");
    for (Trial t:{Normal,MissingRead,MissingWrite,WrongUsage,Overlap})
        @autoreleasepool { manyTextures(device,lib,false,t,trace,wire); }
    for (Trial t:{Normal,InvalidAddress})
        @autoreleasepool { manyTextures(device,lib,true,t,trace,wire); }
    CHECK(trace->launches==29 && trace->records==15830 && trace->copies==10);
    puts("PASS 32 sampled views with 31 read-write images or 16 samplers, 5 rejected bindings");
    for (Trial t:{Normal,MissingRead,MissingWrite,InvalidAddress,Overlap})
        @autoreleasepool { mixed(device,lib,t,trace,wire); }
    CHECK(trace->launches==30);
    for (bool whole:{false,true}) for (auto t:{Normal,MissingRead,MissingWrite,InvalidAddress})
        @autoreleasepool { authored(device,lib,whole,t,trace,wire); }
    CHECK(trace->launches==40);
    largeRead(device,lib,31,trace,wire);
    CHECK(trace->launches==41 && trace->records==15861);
    sampleTables(device,lib,trace,wire);
    puts("PASS 31 static leaf accesses packed into one immutable descriptor at physical overflow");
    indexedRecords(device,lib,trace,wire);
    const auto beforeWriters=trace->launches;
    pointerWriter(device,lib,trace);
    for (auto t:{Normal,MissingRead,MissingWrite,InvalidAddress})
        @autoreleasepool { authored(device,lib,false,t,trace,wire,true); }
    CHECK(trace->launches==beforeWriters+7);
    puts("PASS 14 table writer PM4 launches, 3 dependent reads after simulated retirement and 9 rejected consumers");
    puts("PASS mixed direct and table textures, samplers, two output formats and 4 rejected bindings");
    const auto launches=trace->launches, copies=trace->copies;
    for (bool copy:{false,true}) {
        for (Trial t:{Normal,LateCopy,LateParent,MissingWrite,InvalidAddress,Overlap,ShortLeaf})
            @autoreleasepool { fullStorage(device,lib,copy,t,trace,wire); }
    }
    for (Trial t:{MissingRead,WrongUsage}) @autoreleasepool { fullStorage(device,lib,true,t,trace,wire); }
    CHECK(trace->launches==launches+4 && trace->copies==copies+4);
    for (NSString *name in @[@"storageLimit",@"storageAtomic",@"storageConstant",@"storageField"]) {
        auto fn=[lib newFunctionWithName:name];
        NSError *failure=nil;
        CHECK(fn && ![device newComputePipelineStateWithFunction:fn error:&failure] && failure);
    }
    for (Trial t:{Normal,LateCopy,MissingRow,MissingRead,MissingWrite,InvalidAddress,Misaligned,Overlap,ShortLeaf})
        @autoreleasepool { filterMix(device,lib,t,trace,wire); }
    for (Trial t:{Normal,MissingWrite,WrongUsage,Overlap})
        @autoreleasepool { filterTyped(device,lib,t,trace,wire); }
    puts("PASS 132 typed views spanning 2 tables with 33 pointer records, 3 rejected bindings");
    auto limit=[lib newFunctionWithName:@"bindlessSplitLimit"];
    CHECK(limit && ![device newComputePipelineStateWithFunction:limit error:&error] && error);
    puts("PASS 2 mixed 134-view launches, 3 samplers, late tail, slot 127, 7 bad bindings and aggregate overflow rejected");
    puts("PASS 32 image UAVs, 4 PM4 dispatches, 4 late copies, 12 rejected bindings and 4 rejected pipelines");
}
}

int main(int argc,char **argv)
{
    CHECK(argc==2 || (argc==3 && !std::strcmp(argv[2],"--apple")));
    if (argc==3) {
        @autoreleasepool { suite(MTLCreateSystemDefaultDevice(),@(argv[1]),nullptr,nullptr); }
        return 0;
    }
    for (unsigned limit:{128u<<20,64u<<20,65536u}) @autoreleasepool {
        Trace trace;
        auto channel=std::make_unique<TimelineChannel>();
        auto *wire=channel.get();
        channel->host.device.va_size=256u<<20;
        channel->host.params.max_bo_bytes=limit;
        channel->inspect=[&](HostChannel &host,const NativeAdrenoAbiSubmitBuffer &ib) {
            auto *first=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,4,1));
            if (*first==0x70758005) {
                host.replay(ib);
                ++trace.copies;
            } else trace.inspect(host,ib.iova,ib.bytes/4);
        };
        channel->allow(192+8*6+15+18+5); // Six submissions per read shape and size, plus expanded samplers.
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto device=[[xMetalDevice alloc] initWithSession:session];
        if (limit==128u<<20) suite((id)device,@(argv[1]),&trace,wire);
        else {
            NSError *error=nil;
            auto lib=[(id<MTLDevice>)device newLibraryWithURL:[NSURL fileURLWithPath:@(argv[1])] error:&error];
            CHECK(lib && !error && device.maxBufferLength==limit);
            if (limit==65536) {
                for (unsigned n:{4096u,4097u}) largeRead((id)device,(id)lib,n,&trace,wire);
                CHECK(trace.launches==1 && trace.records==4096);
                puts("PASS 64 KiB device BO limit accepts 4096 records, rejects 4097 without submission");
            } else {
                sampleTable((id)device,(id)lib,million,SampleTrial::SmallBO,&trace,wire);
                CHECK(!trace.launches && !wire->snapshot().submissions);
                puts("PASS 64 MiB BO fits the texture descriptors alone, rejects the extra UAVs before submission");
            }
        }
    }
}
