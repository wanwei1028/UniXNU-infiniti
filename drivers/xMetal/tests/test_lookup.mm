// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalRender.h"
#import "../System/LibraryFiles.h"
#include "../NativeTransformed.hpp"
#include "TimelineChannel.hpp"

using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalLibrary (Testing)
- (const xmetal::air::Library *)catalog;
@end
@interface xMetalRenderPipelineState (Testing)
- (const xmetal::air::Shader *)vertex;
- (const xmetal::air::Shader *)fragment;
@end

namespace {
struct Capture {
    std::map<unsigned,uint32_t> state;
    unsigned draws=0, slots=0;
    bool tiled=false,compressed=false;
    const uint8_t *expected=nullptr;
    bool checkTail=false;
    const uint8_t *alternate=nullptr;
    std::map<uint64_t,unsigned> ends;
    unsigned sequence=0;

    void inspect(HostChannel &host, uint64_t address, size_t count, unsigned depth=0)
    {
        CHECK(depth<3 && count && count<=0xfffff);
        if (!depth) { ends.clear(); sequence=0; }
        const auto *p=reinterpret_cast<const uint32_t *>(host.translate(address,count*4,1));
        for (size_t i=0;i<count;) {
            auto h=p[i++];
            const unsigned type=h>>28, words=h&(type==4?127:16383);
            CHECK((type==4 || type==7) && i+words<=count);
            if (type==4) {
                for (unsigned j=0;j<words;++j) state[((h>>8)&0x3ffff)+j]=p[i+j];
            } else if (((h>>16)&127)==0x3f) {
                CHECK(words==3);
                inspect(host,p[i]|(uint64_t(p[i+1])<<32),p[i+2],depth+1);
            } else if (((h>>16)&127)==0x38) {
                auto addr=[&](unsigned r){return state.at(r)|(uint64_t(state.at(r+1))<<32);};
                CHECK(words==3 && p[i+1]==1 && p[i+2]==4 && state.at(0xa9a7)==slots);
                CHECK(state.at(0xab04)==(0x100|(slots<<9)|(slots<<17)) && state.at(0x8230)==(tiled?0x18:0x8));
                CHECK((state.at(0x8905)!=0)==compressed && ((state.at(0x8800)&0x3ff)!=0)==tiled);
                CHECK(addr(0xa9e0)==addr(0xa9e4)+64*slots);
                const auto *table=reinterpret_cast<const uint32_t *>(host.translate(addr(0xa9e4),80*slots,1));
                if (checkTail) {
                    const auto base=addr(0xa9e4) & ~uint64_t(4095);
                    auto &end=ends[base];
                    CHECK(addr(0xa9e4)==base+end && !(end&63));
                    const auto *page=host.translate(base,4096,1);
                    const auto used=end+80*slots;
                    end=(used+63)&~63u;
                    CHECK(end<=4096);
                    for (unsigned j=used;j<end;++j) CHECK(!page[j]);
                }
                if (slots==3) CHECK(table[2]==(64|(64<<15)) && (table[3]&255)==0x30);
                const auto *lut=table+16*(slots-2), *fb=lut+16;
                CHECK((lut[1]>>17)==12 && lut[2]==65536 && lut[3]==0x158c18 && !lut[4]);
                const auto base=lut[0]|(uint64_t(lut[1]&0x1ffff)<<32);
                const auto *want=alternate && (sequence&1) ? alternate : expected;
                CHECK(host.translate(base,131072,3)==want);
                ++sequence;
                CHECK((fb[4]&7)==(tiled?2:0) && fb[2]==(256|(256<<15)));
                CHECK((fb[0]|(uint64_t(fb[1]&0x1ffff)<<32))==(tiled?state.at(0x8827):addr(0x8825)));
                ++draws;
            }
            i+=words;
        }
        if (!depth) for (const auto &[base,end]:ends) {
            const auto *page=host.translate(base,4096,1);
            for (unsigned j=end;j<4096;++j) CHECK(!page[j]);
        }
    }
};
}

int main(int argc,char **argv)
{
    if (argc!=2 && (argc!=4 || (std::strcmp(argv[3],"cold") && std::strcmp(argv[3],"warm")))) return 2;
    @autoreleasepool {
        Capture capture;
        auto channel=std::make_unique<TimelineChannel>();
        auto *trace=channel.get();
        trace->host.device.va_size=64u<<20;
        trace->host.params.max_bo_bytes=8u<<20; // Up to 1088 draws in one IB.
        trace->inspect=[&](HostChannel &h,const NativeAdrenoAbiSubmitBuffer &ib){capture.inspect(h,ib.iova,ib.bytes/4);};
        trace->allow(24);
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto d=[[xMetalDevice alloc] initWithSession:session];
        NSError *error=nil;
        auto lib=[d newLibraryWithFile:[NSString stringWithUTF8String:argv[1]] error:&error];
        CHECK(lib && !error);
        if (argc==4) CHECK(const_cast<xmetal::air::Library *>(lib.catalog)->enableGraphicsCache(argv[2]));
        auto queue=[d newCommandQueue];
        auto vertices=[d newBufferWithLength:4096 options:MTLResourceStorageModeShared];
        auto table=[d newBufferWithLength:131072+64 options:MTLResourceStorageModeShared];
        auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                               width:64 height:64 mipmapped:NO];
        td.storageMode=MTLStorageModeShared;
        td.usage=MTLTextureUsageShaderRead;
        auto noise=[d newTextureWithDescriptor:td];
        CHECK(queue && vertices && table && noise);
        capture.expected=static_cast<const uint8_t *>(table.contents)+64;
        td.usage=MTLTextureUsageRenderTarget;
        td.width=td.height=256;
        auto pd=[MTLRenderPipelineDescriptor new];
        pd.colorAttachments[0].pixelFormat=MTLPixelFormatRGBA8Unorm;
        auto vd=[MTLVertexDescriptor vertexDescriptor];
        for (unsigned i:{0u,1u,3u}) {
            auto a=vd.attributes[i];
            a.bufferIndex=30;
            a.offset=i==3?24:i*16;
            a.format=i==1?MTLVertexFormatFloat2:MTLVertexFormatFloat4;
        }
        vd.layouts[30].stride=40;
        pd.vertexDescriptor=vd;
        auto live=[NSMutableArray<xMetalRenderPipelineState *> array];
        for (NSString *suffix in @[@"lpf",@"lph"])
        for (NSString *stem in @[@"p3_clamp",@"edr_clamp",@"color_edr",@"edr_scale"]) @autoreleasepool {
            auto vs=[lib newFunctionWithName:[@"std_vert1_" stringByAppendingString:suffix]];
            auto name=[NSString stringWithFormat:@"%@_%@",stem,suffix];
            auto fs=[lib newFunctionWithName:name];
            auto p=[d newRenderPipelineStateWithDescriptor:pd vertexFunction:vs fragmentFunction:fs error:&error];
            if (!p) NSLog(@"%@ %@",name,error);
            CHECK(p && !error);
            [live addObject:p];
            const auto &l=p.fragment->interpolated();
            capture.slots=[stem isEqualToString:@"edr_scale"]?3:2;
            CHECK(l.lookupIndex==7 && l.lookupBytes==131072 && l.framebufferMask==1 &&
                  l.descriptorCount()==capture.slots && p.fragment->binary().texture_count==capture.slots);
            if (capture.slots==3) CHECK(l.textureIndex==9 && l.inlineSampler.enabled);
            auto pass=[xMetalRenderPassDescriptor new];
            pass.loadAction=MTLLoadActionLoad;
            pass.storeAction=MTLStoreActionStore;
            for (auto mode:{xMetalRenderModeSysmem,xMetalRenderModeGmem,xMetalRenderModeGmemCompressed})
            for (unsigned off:{0u,63u,66u,64u}) @autoreleasepool {
                capture.state.clear();
                capture.tiled=mode!=xMetalRenderModeSysmem;
                capture.compressed=mode==xMetalRenderModeGmemCompressed;
                td.storageMode=capture.compressed?MTLStorageModePrivate:MTLStorageModeShared;
                td.allowGPUOptimizedContents=capture.compressed;
                pass.executionMode=mode;
                pass.colorTexture=[d newTextureWithDescriptor:td];
                auto cmd=[queue commandBuffer];
                auto e=[cmd renderCommandEncoderWithDescriptor:pass];
                CHECK(e);
                [e setRenderPipelineState:p];
                [e setVertexBuffer:vertices offset:0 atIndex:30];
                for (auto u:p.vertex->interpolated().buffers)
                    [e setVertexBytes:vertices.contents length:u.bytes atIndex:u.index];
                for (auto u:l.buffers) [e setFragmentBytes:vertices.contents length:u.bytes atIndex:u.index];
                if (off) [e setFragmentBuffer:table offset:off atIndex:7];
                if (l.sampled()) [e setFragmentTexture:noise atIndex:9];
                [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                [e endEncoding];
                auto before=trace->snapshot().submissions;
                [cmd commit];
                [cmd waitUntilCompleted];
                if (off!=64) CHECK(cmd.status==MTLCommandBufferStatusError && !cmd.submittedFence &&
                                   trace->snapshot().submissions==before);
                else {
                    if (cmd.error) NSLog(@"%@ %@",name,cmd.error);
                    CHECK(cmd.status==MTLCommandBufferStatusCompleted && cmd.submittedFence &&
                          trace->snapshot().submissions==before+1 && capture.draws==before+1);
                }
            }
        }
        CHECK(capture.draws==24 && live.count==8);
        if (argc==4) {
            auto hits=lib.catalog->graphicsCacheHits();
            std::printf("QuartzCore LUT %s %llu/10 stage hits\n",argv[3],hits);
            CHECK(hits==(!std::strcmp(argv[3],"warm")?10:0));
        }
        std::puts("PASS host QuartzCore 8 lookup PSOs, 24 draws, 72 rejected bindings");

        // Model the native GOP service on the same device as CA. No test
        // host rendering, and no change to the existing capture oracle.
        auto p=live.firstObject;
        auto alternate=[d newBufferWithLength:131072+64 options:MTLResourceStorageModeShared];
        CHECK(alternate);
        capture.alternate=static_cast<const uint8_t *>(alternate.contents)+64;
        auto second=[d newCommandQueue];
        td.storageMode=MTLStorageModeShared;
        td.allowGPUOptimizedContents=NO;
        auto a=[d newTextureWithDescriptor:td], b=[d newTextureWithDescriptor:td];
        CHECK(a && b && second);
        capture.slots=2;
        capture.tiled=capture.compressed=false;
        capture.checkTail=true;
        auto record=[&](unsigned n, bool alt=false) {
            auto pass=[xMetalRenderPassDescriptor new];
            pass.colorTexture=alt?b:a;
            pass.loadAction=MTLLoadActionLoad;
            pass.storeAction=MTLStoreActionStore;
            pass.executionMode=xMetalRenderModeSysmem;
            auto cmd=[(alt?second:queue) commandBuffer];
            auto e=[cmd renderCommandEncoderWithDescriptor:pass];
            CHECK(e && n);
            [e setRenderPipelineState:p];
            [e setVertexBuffer:vertices offset:0 atIndex:30];
            for (auto u:p.vertex->interpolated().buffers)
                [e setVertexBytes:vertices.contents length:u.bytes atIndex:u.index];
            for (auto u:p.fragment->interpolated().buffers)
                [e setFragmentBytes:vertices.contents length:u.bytes atIndex:u.index];
            if (p.fragment->interpolated().sampled()) [e setFragmentTexture:noise atIndex:9];
            for (unsigned i=0;i<n;++i) {
                [e setFragmentBuffer:(i&1)?alternate:table offset:64 atIndex:7];
                [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
            }
            [e endEncoding];
            return cmd;
        };
        auto submit=[&](unsigned n) {
            const auto before=trace->snapshot();
            auto cmd=record(n);
            trace->allow(1);
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(!cmd.error && cmd.submittedFence && cmd.status==MTLCommandBufferStatusCompleted);
            const auto after=trace->snapshot();
            CHECK(after.submissions==before.submissions+1 && after.waits==before.waits+1);
            return after.allocations-before.allocations;
        };
        auto marker=[&] {
            auto cmd=record(1);
            CHECK(!session->beginScanout((__bridge const void *)cmd));
            [cmd commit];
            return cmd;
        };
        auto report=[&](auto cmd) {
            [cmd waitUntilCompleted];
            auto r=session->endScanout((__bridge const void *)cmd);
            CHECK(!cmd.error && r.fence && r.retired && !r.failure);
            return r.descriptors;
        };
        const auto base=session->allocatedSize();
        CHECK(submit(68)==69 && session->allocatedSize()==base);
        session->startComposition();
        // Two slots take 160 bytes, aligned to 192. Check exact fit,
        // rollover, poisoned tails and distinct bindings in adjacent slices.
        CHECK(submit(21)==2 && submit(22)==2 && submit(68)==3);
        CHECK(submit(68)==1 && session->allocatedSize()==base+4*4096);
        trace->allow(1);
        const auto packed=report(marker());
        CHECK(packed.draws==179 && packed.hitDraws==131 && packed.pages==11 &&
              packed.hits==7 && packed.packed==168 && !packed.excess &&
              packed.peak==4 && packed.idle==4 && !packed.pending);
        session->trimScanoutPages();
        CHECK(session->allocatedSize()==base);
        session->startComposition();
        // Three slots occupy 256 bytes. Keep the 68-page pressure test
        // with 16 distinct tables per physical page.
        p=live.lastObject;
        capture.slots=3;
        constexpr unsigned perPage=16;
        CHECK(submit(68*perPage)==69 && session->allocatedSize()==base+64*4096);
        {
            std::lock_guard<std::mutex> guard(trace->mutex);
            unsigned pages=0;
            for (auto &[id,bo]:trace->host.bos) {
                if (!bo.mapped || bo.permissions!=1 || bo.bytes!=4096) continue;
                CHECK(bo.leased);
                std::memset(bo.data,0xa5,4096);
                ++pages;
            }
            CHECK(pages==64);
        }
        CHECK(submit(68*perPage)==5 && session->allocatedSize()==base+64*4096);
        trace->allow(1);
        auto metrics=report(marker());
        CHECK(metrics.draws==packed.draws+136*perPage && metrics.hitDraws==packed.hitDraws+64*perPage &&
              metrics.pages==packed.pages+136 && metrics.packed==packed.packed+136*(perPage-1) &&
              metrics.hits==packed.hits+64 && metrics.excess==8 && metrics.peak==68 &&
              metrics.idle==64 && !metrics.pending);

        // Mapping pressure frees all spare pages, retries once, never
        // treats a refused mapping as valid.
        const auto atPressure=trace->snapshot();
        trace->host.failMap=true;
        std::unique_ptr<Buffer> refused;
        CHECK(session->newBuffer(4096,refused)==kIOReturnNoMemory && !refused);
        trace->host.failMap=false;
        CHECK(session->allocatedSize()==base && trace->snapshot().frees==atPressure.frees+66);
        CHECK(submit(32*perPage)==33);
        trace->rejectSubmission(kIOReturnUnsupported);
        auto bad=record(32*perPage);
        [bad commit];
        [bad waitUntilCompleted];
        CHECK(bad.error && !bad.submittedFence && session->allocatedSize()==base);

        // A later, already accepted queue must stay leased through a
        // display disconnect. Retirement cannot refill the next epoch.
        CHECK(submit(32*perPage)==33);
        const auto initial=trace->snapshot();
        auto watch=marker();
        trace->await(initial.submissions+1,initial.waits+1);
        auto waiting=record(32*perPage,true);
        [waiting commit];
        trace->await(initial.submissions+2,initial.waits+1);
        trace->allow(1);
        metrics=report(watch);
        CHECK(metrics.pending==32 && !metrics.idle);
        trace->await(initial.submissions+2,initial.waits+2);
        const auto held=session->allocatedSize();
        CHECK(held>base+32*4096);
        session->trimScanoutPages();
        session->startComposition();
        CHECK(session->allocatedSize()==held);
        trace->allow(1);
        [waiting waitUntilCompleted];
        CHECK(!waiting.error && session->allocatedSize()==base);
        CHECK(submit(32*perPage)==33 && submit(32*perPage)==1);

        // Both command buffers need unique table pages until their own
        // receipts retire. Only 64 of the 72 pages may remain resident.
        const auto pair=trace->snapshot();
        auto first=record(32*perPage);
        [first commit];
        trace->await(pair.submissions+1,pair.waits+1);
        auto next=record(40*perPage,true);
        [next commit];
        trace->await(pair.submissions+2,pair.waits+1);
        CHECK(trace->snapshot().allocations==pair.allocations+42);
        trace->allow(2);
        [first waitUntilCompleted];
        [next waitUntilCompleted];
        CHECK(!first.error && !next.error && session->allocatedSize()==base+64*4096);
        trace->allow(1);
        const auto final=report(marker());
        CHECK(!final.pending && final.peak==72 && final.idle==64 && final.excess==metrics.excess+8);
        session->trimScanoutPages();
        CHECK(session->allocatedSize()==base && submit(32)==33 && session->allocatedSize()==base);
        // An ambiguous WaitFence quarantines both the live IB and the
        // descriptors until client close. No trim may unmap them early.
        session->startComposition();
        CHECK(submit(32*perPage)==33);
        const auto warm=trace->snapshot();
        trace->fault=TimelineChannel::Timeout;
        trace->allow(1);
        auto failed=record(32*perPage);
        [failed commit];
        [failed waitUntilCompleted];
        CHECK(failed.error && session->scanoutFailure()==kIOReturnTimeout);
        const auto quarantined=session->allocatedSize();
        session->trimScanoutPages();
        CHECK(quarantined>base+32*4096 && session->allocatedSize()==quarantined &&
              trace->snapshot().frees==warm.frees && trace->snapshot().unmaps==warm.unmaps);
        std::puts("PASS CA descriptor reuse, 64-page bound, zero tails, pressure, rejection, in-flight trim, reconnect and quarantine");
    }
}
