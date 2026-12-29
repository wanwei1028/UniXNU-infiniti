// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "xMetalRender.h"
#import "RecordedWork.hpp"
#import "System/LibraryStorage.hpp"
#include "NativePrograms.hpp"
#include "NativeRenderScope.hpp"
#include "HostChannel.hpp"
#include "IB2Oracle.hpp"
#include "A840Context.hpp"
#include <xMetal/tests/A8xxRenderOracle.hpp>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
namespace gpu = xmetal::a8xx;
namespace v = gpu::vsc;

@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalRenderPipelineState (Testing)
- (BOOL)pinPrograms:(BorrowedResources::Programs &)programs;
@end

namespace {
enum class Feedback { Good, Overflow, DualOverflow, Corrupt };
enum class Shape { Forced, Panel, Layers, Clipped, Mixed, Readable, Writable };
struct Scenario {
    gpu::RenderMode mode;
    unsigned draws;
    Shape shape = Shape::Forced;
    Feedback feedback = Feedback::Good;
    uint32_t rejectPermissions = 0;
    IOReturn error = kIOReturnSuccess;
    unsigned passes = 1, capacity = 0;
    bool split = false;
};
constexpr uint32_t matrixTag = 0x3f812bc1;

struct Inspect final : Channel {
    HostChannel host;
    const xMetalBinary *vertex = nullptr;
    xMetalBinningView bin{};
    v::Plan plan{};
    gpu::Pass pass{};
    gpu::RenderTargets target{};
    Feedback feedback{};
    uint32_t rejectPermissions = 0;
    IOReturn allocationError = kIOReturnSuccess;
    unsigned draws = 0, strips = 0, rejected = 0;
    unsigned blits = 0, compressed = 0;
    unsigned roots = 1, capacity = 0;
    std::vector<uint64_t> leases;
    explicit Inspect(Events &e) : host(e)
    {
        host.device.va_size = 256u << 20;
        host.params.max_bo_bytes = 64u << 20;
    }
    IOReturn map(uint32_t t, void **a, uint64_t *n) override { return host.map(t,a,n); }
    IOReturn unmap(uint32_t t, void *a) override { return host.unmap(t,a); }
    IOReturn close() override { return host.close(); }
    void child(const uint32_t *data, size_t count, bool position)
    {
        unsigned vs = 0, fs = 0, commands = 0, modes = 0;
        unsigned stereoPc = 0, stereoVfd = 0, stereoVpc = 0, stereoGras = 0;
        CHECK(ib2_test::walk(data,count,[&](size_t, bool reg, uint32_t key, const uint32_t *p, uint32_t n) {
            if (reg && key == 0xa81b) {
                CHECK(n == 3 && !p[0]);
                const auto addr = ib2_test::address(p+1);
                const auto code = position ? bin.code : vertex->code;
                const auto size = position ? bin.code_bytes : vertex->code_bytes;
                for (const auto &[_,bo] : host.bos) {
                    if (bo.va > addr || addr-bo.va >= bo.bytes) continue;
                    CHECK((addr != bo.va) == position && size <= bo.bytes-(addr-bo.va));
                    CHECK(bo.permissions == 1 && !bo.mapped && !bo.leased && bo.data);
                    CHECK(!std::memcmp(static_cast<const uint8_t *>(bo.data)+(addr-bo.va),code,size));
                    ++vs;
                }
            }
            if (reg && key == 0xa007) { CHECK(n == 1 && p[0] == unsigned(position)); ++modes; }
            if (reg && key == 0x9b09) { CHECK(n == 1 && p[0] == 6); ++stereoPc; }
            if (reg && key == 0xa008) { CHECK(n == 1 && p[0] == 6); ++stereoVfd; }
            if (reg && key == 0x931a) { CHECK(n == 1 && p[0] == 6); ++stereoVpc; }
            if (reg && key == 0x90c1) { CHECK(n == 1 && p[0] == 0); ++stereoGras; }
            if (reg && key == 0xa827) CHECK(p[0] == (0x100u | (vertex->constant_vec4s>>2)));
            if (reg && key == 0xa982) ++fs;
            if (position && reg && key == 0xa803) CHECK(p[0] == (bin.position_reg | 0xf00u));
            if (position && reg && key >= 0xa0d0 && key < 0xa0d0+8) {
                const auto slot = key-0xa0d0;
                CHECK(slot < bin.attribute_count);
                const auto &i = bin.inputs[slot];
                CHECK(p[0] == (bin.active_inputs & (1ull<<slot) ?
                    uint32_t(i.mask) | (uint32_t(i.reg)<<4) : 0xfc0u));
            }
            if (!reg && key == 0x38) {
                // Stereo controls are replayed for each draw, even on a
                // pipeline hit. Check ordering as well as the packet count.
                CHECK(stereoPc == commands+1 && stereoVfd == commands+1 &&
                      stereoVpc == commands+1 && stereoGras == commands+1);
                const bool strip = commands < strips;
                CHECK(n == 3 && p[0] == (strip ? 0x186 : 0x184) && p[1] == 1 && p[2] == (strip ? 4 : 3));
                ++commands;
            }
            return reg || (key != 0x3f && key != 0x26);
        }));
        CHECK(vs == 1 && modes == draws && fs == (position ? 0 : 1) && commands == draws);
        CHECK(stereoPc == draws && stereoVfd == draws && stereoVpc == draws && stereoGras == draws);
        CHECK(std::count(data,data+count,matrixTag) == draws);
    }
    void inspect(const NativeAdrenoAbiSubmitBuffer &ib)
    {
        const auto &bo = host.bo(ib.handle);
        const auto *root = static_cast<const uint32_t *>(bo.data);
        const auto &s = plan.memory;
        uint64_t scratch = 0, render = 0, position = 0;
        unsigned calls = 0, bins = 0, checks = 0, overrides = 0, cleared = 0;
        unsigned regToMem = 0, memToScratch = 0, regTests = 0, condExecs = 0;
        gpu::DrawStream renderIB{}, positionIB{};
        constexpr auto common = sm8850gpu::context::commonWords;
        const auto ibWords = ib.bytes/4;
        CHECK(ibWords > common);
        CHECK(ib2_test::walk(root+common,ibWords-common,[&](size_t, bool reg, uint32_t key, const uint32_t *p, uint32_t n) {
            if (reg && key == 0xc10)
                CHECK(n == 32 && std::equal(p,p+n,plan.layout.visibility.config.begin()));
            if (reg) return true;
            if (key == 0x56) {
                CHECK(plan.pipes && n == 9);
                if (!scratch) {
                    scratch = ib2_test::address(p+7);
                    CHECK(scratch && ib2_test::address(p+1) == scratch+s.draws && ib2_test::address(p+4) == scratch+s.sizes);
                } else {
                    CHECK(!cleared && calls == bins + 1 &&
                          !ib2_test::address(p+1) && !ib2_test::address(p+4) && !ib2_test::address(p+7));
                    ++cleared;
                }
            }
            if (key == 0x3e) {
                CHECK(n == 3 && scratch && ib2_test::address(p+1) == scratch + s.state);
                ++regToMem;
            }
            if (key == 0x49) {
                CHECK(n == 4 && scratch && p[0] == v::count && p[1] == 0 &&
                      ib2_test::address(p+2) == scratch + s.state);
                ++memToScratch;
            }
            if (key == 0x39) {
                CHECK(n == 1 && scratch && (p[0] & (1u << 18)));
                ++regTests;
            }
            if (key == 0x47) {
                CHECK(n == 2 && scratch && (p[0] >> 28) == 1u && p[1] > 0 && p[1] <= 0xffffffu);
                ++condExecs;
            }
            if (key == 0x45) {
                const bool prim = checks & 1;
                const auto pitch = prim ? s.pitch.primitive : s.pitch.draw;
                CHECK(n == 8 && scratch && calls == 1 && !bins);
                CHECK(ib2_test::address(p+5) == scratch + (prim ? s.primitiveFeedback : s.drawFeedback));
                CHECK(p[3] == pitch-v::pad && p[7] == pitch);
                ++checks;
            }
            if (key == 0x2e) {
                CHECK(n == 5 && scratch && checks == 2*plan.pipes && calls == bins+1);
                const auto grid = plan.layout.grid;
                const auto row = bins/grid.width, col = bins%grid.width;
                gpu::Tile t{};
                CHECK(gpu::getTile(plan.layout,row&1 ? grid.width-1-col : col,row,t));
                CHECK(p[0] == (0x10000001u | (plan.layout.visibility.tileCount[t.pipe]<<16) | (t.slot<<22)));
                CHECK(p[1] == (1u<<t.slot) && p[2] == t.pipe*s.pitch.draw && p[3] == t.pipe*4 &&
                      p[4] == t.pipe*s.pitch.primitive);
                ++bins;
            }
            if (key == 0x64) {
                const bool epilogue = scratch && bins && calls == bins + 1;
                CHECK(n == 1 && p[0] == unsigned(!scratch || !calls || epilogue));
                ++overrides;
            }
            if (key == 0x3f) {
                const auto addr = ib2_test::address(p);
                CHECK(n == 3 && addr >= bo.va+ib.bytes && addr-bo.va < bo.bytes &&
                      uint64_t(p[2])*4 <= bo.bytes-(addr-bo.va));
                const bool first = scratch && !calls;
                (first ? positionIB : renderIB) = {bo.va,bo.bytes,uint32_t((addr-bo.va)/4),p[2]};
                if (first) position = addr;
                else {
                    if (!render) render = addr;
                    CHECK(addr == render && (!position || addr+4ull*p[2] <= position));
                }
                child(root+(addr-bo.va)/4,p[2],first);
                ++calls;
            }
            return true;
        }));
        const bool fallback = allocationError || (capacity && leases.size() >= capacity);
        if (!plan.pipes || fallback) {
            CHECK(!scratch && !bins && !checks && render && !position);
            CHECK(calls == (fallback ? plan.layout.grid.width*plan.layout.grid.height : 1u));
            std::printf("IB2 draws=%u strips=%u renderCalls=%u\n",draws,strips,calls);
            return;
        }
        CHECK(scratch && render && position && calls == bins+1 && checks == 2*plan.pipes);
        CHECK(bins == plan.layout.grid.width*plan.layout.grid.height && overrides == bins+3 && cleared == 1);
        CHECK(regToMem == 1 && memToScratch == 1 && regTests == 2*bins && condExecs == 2*bins);
        v::Serial serial{{host.device.va_start,host.device.va_size,host.params.max_bo_bytes},
                         {scratch,s.allocation},positionIB,s.pitch,draws};
        std::vector<uint32_t> copy(renderIB.rootCapacity);
        // A real root begins with cache maintenance. An isolated tile
        // loop must supply that transition itself. Qualify both paths.
        CHECK(ib.bytes/4 > common && copy.size() > common &&
              std::equal(root,root+common,sm8850gpu::context::prefix.begin()));
        std::copy_n(sm8850gpu::context::prefix.begin(),common,copy.begin());
        uint32_t used = common;
        CHECK(v::emit(pass,target,renderIB,copy.data(),used,serial) && used > common && used <= ib.bytes/4);
        const auto *transition = root+ib.bytes/4-(used-common);
        CHECK(std::equal(copy.begin()+common,copy.begin()+used,transition));
        CHECK(ib2_test::walk(root+common,transition-root-common,
              [](size_t,bool reg,uint32_t key,const uint32_t *,uint32_t length) {
                  return reg && (key>0x88e5u || key+length<=0x88e5u);
              }));
        const auto loopWords = used-common;
        used = 0;
        CHECK(v::emit(pass,target,renderIB,copy.data(),used,serial) && used == loopWords+9);
        for (unsigned k=0;k<4;++k) {
            constexpr uint32_t events[]={0x21,0x20,0x19,0x18};
            CHECK(copy[2*k]==sm8850gpu::pkt7(0x46,1) && copy[2*k+1]==events[k]);
        }
        CHECK(copy[8]==sm8850gpu::pkt7(0x26,0) &&
              std::equal(copy.begin()+9,copy.begin()+used,transition));
        for (unsigned i=0; i<7; ++i) {
            auto bad = serial;
            if (!i) bad.scratch.base = target.color[0].base;
            if (i == 1) bad.scratch.base = bo.va;
            if (i == 2) bad.scratch.bytes -= 4096;
            if (i == 3) bad.bins.rootCapacity = renderIB.rootCapacity;
            if (i == 4) bad.bins.base += 4096;
            if (i == 5) bad.bins.bodyWords = UINT32_MAX;
            if (i == 6) bad.range.size -= 1;
            used = 0;
            CHECK(!v::emit(pass,target,renderIB,copy.data(),used,bad) && !used);
            ++rejected;
        }
        auto *mem = reinterpret_cast<uint32_t *>(host.translate(scratch,s.allocation,3));
        CHECK(!mem[s.drawFeedback/4] && !mem[s.primitiveFeedback/4]);
        for (const auto prior : leases) CHECK(prior+s.allocation<=scratch || scratch+s.allocation<=prior);
        leases.push_back(scratch);
        if (feedback != Feedback::Good && leases.size()==1) mem[s.drawFeedback/4] = s.pitch.draw;
        if (feedback == Feedback::DualOverflow && leases.size()==2) mem[s.primitiveFeedback/4] = s.pitch.primitive;
        // The second guard must still be checked after the first pass overflows.
        if (feedback == Feedback::Corrupt && leases.size()==2) mem[s.payload/4] ^= 1;
        std::printf("VSC draws=%u tiles=%u checks=%u drawPitch=%u feedback=%u\n",
                    draws,bins,checks,s.pitch.draw,unsigned(feedback));
    }
    IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t size) override
    {
        if (method == NativeAdrenoMethodBoMap && rejectPermissions) {
            NativeAdrenoAbiBoMap request{};
            CHECK(n == sizeof(request));
            std::memcpy(&request,in,n);
            if (request.permissions == rejectPermissions) {
                if (rejectPermissions == 3) CHECK(host.bo(request.handle).bytes == plan.memory.allocation);
                rejectPermissions = 0;
                if (allocationError != kIOReturnBadMessageID) return allocationError;
                host.wrongVA = true;
                const auto status = host.call(method,in,n,out,size);
                host.wrongVA = false;
                return status;
            }
        }
        if (method != NativeAdrenoMethodWaitFence) return host.call(method,in,n,out,size);
        NativeAdrenoAbiWaitFence wait{};
        CHECK(in && n == sizeof(wait) && !out && !size && host.busy);
        std::memcpy(&wait,in,n);
        CHECK(wait.fence == host.events.submissions);
        CHECK(host.batch.buffer_count == (blits ? blits : roots));
        if (!blits) for (unsigned i=0;i<roots;++i) inspect(host.batch.buffers[i]);
        for (unsigned i=0; i<blits; ++i) {
            if (blits == 3 && i == 1) continue;
            const auto &ib = host.batch.buffers[i];
            auto *words = static_cast<const uint32_t *>(host.bo(ib.handle).data);
            constexpr auto prefix = sm8850gpu::context::commonWords;
            a8xx_test::PassTrace t;
            CHECK(ib.bytes > prefix*4 && t.decode(words+prefix,ib.bytes/4-prefix));
            CHECK(t.loads == 1 && t.stores == 1 && t.compressed == compressed && !t.jumps && !t.clears);
        }
        ++host.events.waits;
        host.busy = false;
        return kIOReturnSuccess;
    }
};

void transfers(xMetalDevice *device, xMetalCommandQueue *queue, Inspect &c)
{
    enum Case { Repeated, Region, Encoder, Upload, Readback, Borrowed, Linear, Fence };
    c.host.allowBatch = true;
    auto desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                                  width:1272 height:2772 mipmapped:NO];
    desc.storageMode = MTLStorageModePrivate;
    desc.allowGPUOptimizedContents = YES;
    desc.usage = MTLTextureUsageRenderTarget;
    auto from = [device newTextureWithDescriptor:desc], to = [device newTextureWithDescriptor:desc];
    desc.storageMode = MTLStorageModeShared;
    desc.allowGPUOptimizedContents = NO;
    auto shared = [device newTextureWithDescriptor:desc];
    auto a = [device newBufferWithLength:256 options:0], b = [device newBufferWithLength:256 options:0];
    CHECK(from && to && shared && a && b);
    for (auto test : {Repeated,Region,Encoder,Upload,Readback,Borrowed,Linear,Fence}) @autoreleasepool {
        auto src = test == Upload ? shared : from, dst = test == Readback ? shared : to;
        auto cmd = test == Borrowed ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
        auto enc = [cmd blitCommandEncoder];
        [enc copyFromTexture:src toTexture:dst];
        if (test == Encoder) { [enc endEncoding]; enc = [cmd blitCommandEncoder]; }
        if (test == Linear) [enc copyFromBuffer:a sourceOffset:0 toBuffer:b destinationOffset:0 size:256];
        if (test == Fence) [enc updateFence:[device newFence]];
        if (test == Region) {
            const auto origin = MTLOriginMake(16,8,0);
            [enc copyFromTexture:src sourceSlice:0 sourceLevel:0 sourceOrigin:origin sourceSize:MTLSizeMake(32,16,1)
                       toTexture:dst destinationSlice:0 destinationLevel:0 destinationOrigin:origin];
        } else [enc copyFromTexture:src toTexture:dst];
        [enc endEncoding];
        c.compressed = test == Upload || test == Readback ? 1 : 2;
        c.blits = test == Linear ? 3 : 2;
#if XMETAL_ESTIMATED_FRAGMENTS
        if (test == Repeated) c.blits = 1;
#endif
        const auto previous = c.host.events.waits;
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(cmd.status == MTLCommandBufferStatusCompleted && c.host.events.waits == previous+1);
        if (test == Repeated) std::printf("Private duplicate LOAD/STORE pairs=%u\n",c.blits);
    }
    c.blits = 0;
    c.host.allowBatch = false;
}
} // namespace

int main(int argc, char **argv)
{
    CHECK(argc == 4);
    Events events;
    @autoreleasepool {
        auto channel = std::make_unique<Inspect>(events);
        auto &c = *channel;
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(channel),session));
        auto device = [[xMetalDevice alloc] initWithSession:session];
        auto queue = [device newCommandQueue];
        transfers(device,queue,c);
        auto expected = events.submissions;
        auto data = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:argv[1]]];
        std::string reason;
        auto owner = xmetal::air::Library::open(static_cast<const uint8_t *>(data.bytes),data.length,reason);
        CHECK(owner && owner->enableGraphicsCache(argv[2]));
        const auto *catalog = owner.get();
        auto lib = [[xMetalLibrary alloc] initWithDevice:device catalog:std::move(owner) error:nullptr];
        auto desc = [xMetalRenderPipelineDescriptor new];
        desc.vertexFunction = [lib newFunctionWithName:@"panel"];
        desc.fragmentFunction = [lib newFunctionWithName:@"disabled"];
        desc.colorPixelFormat = MTLPixelFormatRGBA8Unorm;
        auto vd = [MTLVertexDescriptor vertexDescriptor];
        vd.attributes[0].format = vd.attributes[1].format = MTLVertexFormatFloat4;
        vd.attributes[1].offset = 16;
        vd.layouts[0].stride = 32;
        desc.vertexDescriptor = vd;
        auto state = [device newRenderPipelineStateWithDescriptor:desc error:nullptr];
        BorrowedResources::Programs programs;
        CHECK([state pinPrograms:programs] && programs.size() == 2 && programs[0]->directGraphics);
        c.vertex = &programs[0]->primary->binary();
        CHECK(catalog->graphicsCacheHits() == std::strtoul(argv[3],nullptr,10));
        std::printf("VSC stages %llu/2 cache hits\n",catalog->graphicsCacheHits());
        CHECK(xmetal_binary_binning(c.vertex,&c.bin,nullptr,0));
        CHECK(c.bin.code && c.bin.code != c.vertex->code);
        v::Pitch pitch{};
        using Mode = gpu::RenderMode;
        constexpr Scenario steps[] = {
            // The panel fits a single tile. Exercise the same draw counts
            // with a larger target to force binning and compressed replay.
            {Mode::Gmem,1,Shape::Panel}, {Mode::Gmem,4},
            {Mode::Gmem,67,Shape::Panel}, {Mode::Gmem,68,Shape::Panel},
            {Mode::Gmem,69,Shape::Panel}, {Mode::Gmem,68,Shape::Panel},
            {Mode::Gmem,67}, {Mode::GmemCompressed,67},
            {Mode::Gmem,68}, {Mode::GmemCompressed,68},
            {Mode::Gmem,69}, {Mode::GmemCompressed,69},
            {Mode::Gmem,68}, {Mode::GmemCompressed,68},
            {Mode::Gmem,4,Shape::Forced,Feedback::Good,1,kIOReturnBadMessageID},
            {Mode::Gmem,4,Shape::Forced,Feedback::Good,3,kIOReturnBadMessageID},
            {Mode::Gmem,4,Shape::Forced,Feedback::Good,1,kIOReturnNoSpace},
            {Mode::Gmem,4,Shape::Forced,Feedback::Good,3,kIOReturnNoMemory},
            {Mode::Gmem,4,Shape::Forced,Feedback::Good,3,kIOReturnNoResources},
            {Mode::Gmem,4,Shape::Forced,Feedback::Good,0,0,7,6},
            {Mode::GmemCompressed,4,Shape::Forced,Feedback::Good,0,0,2,0,true},
#if XMETAL_ESTIMATED_FRAGMENTS
            {Mode::Gmem,4,Shape::Layers}, {Mode::Sysmem,4,Shape::Clipped},
            {Mode::Sysmem,4,Shape::Mixed}, {Mode::Sysmem,2,Shape::Layers},
            {Mode::Gmem,4,Shape::Readable,Feedback::Good,0,0,2},
            {Mode::Sysmem,2,Shape::Readable}, {Mode::Sysmem,4,Shape::Writable},
#endif
            {Mode::Gmem,1,Shape::Forced,Feedback::Overflow}, {Mode::GmemCompressed,1},
            {Mode::Gmem,1,Shape::Forced,Feedback::DualOverflow,0,0,2},
            {Mode::Gmem,1,Shape::Forced,Feedback::Good,0,0,2},
            {Mode::Gmem,1,Shape::Forced,Feedback::Corrupt,0,0,2,0,true}
        };
        for (const auto &step : steps) @autoreleasepool {
            const bool panel = step.shape == Shape::Panel;
            const bool automatic = !panel && step.shape != Shape::Forced;
            const bool compressed = step.mode == Mode::GmemCompressed;
            c.feedback = step.feedback;
            c.leases.clear();
            c.capacity = step.capacity;
            c.roots = step.split ? 1 : step.passes;
            c.host.allowBatch = c.roots > 1;
            c.draws = step.draws;
            c.strips = automatic ? c.draws-(step.shape == Shape::Mixed) : 0;
            auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:desc.colorPixelFormat
                                         width:panel ? 1272 : 3072 height:panel ? 2772 : 4096 mipmapped:NO];
            td.storageMode = compressed ? MTLStorageModePrivate : MTLStorageModeShared;
            td.allowGPUOptimizedContents = compressed;
            td.usage = MTLTextureUsageRenderTarget;
            if (step.shape==Shape::Readable || step.shape==Shape::Writable) td.usage |= MTLTextureUsageShaderRead;
            if (step.shape==Shape::Writable) td.usage |= MTLTextureUsageShaderWrite;
            auto p = [xMetalRenderPassDescriptor new];
            p.colorTexture = [device newTextureWithDescriptor:td];
            p.executionMode = automatic ? xMetalRenderModeAutomatic :
                               compressed ? xMetalRenderModeGmemCompressed : xMetalRenderModeGmem;
            p.loadAction = MTLLoadActionLoad;
            p.storeAction = MTLStoreActionStore;
            auto scope = renderScope(p);
            CHECK(scope);
            c.pass = scope->pass;
            if (automatic) CHECK(c.pass.mode == Mode::Automatic && !c.pass.estimatedFragments);
            c.pass.mode = step.mode;
            c.target.color[0] = {p.colorTexture.backing->gpuAddress(),p.colorTexture.backing->length()};
            c.plan = {};
            auto decision = v::plan(c.pass,{c.draws},pitch,c.host.params.max_bo_bytes,c.plan);
            CHECK(decision == (panel ? v::Decision::TooFewTiles : step.mode == Mode::Sysmem ?
                               v::Decision::Sysmem : v::Decision::SerialAudit));
            auto command = [queue commandBuffer];
            float vertices[4][8] = {{-1,-1,0,1,1,0,0,1}, {1,-1,0,1,0,1,0,1},
                                    {-1,1,0,1,0,0,1,1}, {1,1,0,1,1,1,1,1}};
            uint32_t matrix[16]{};
            matrix[0] = matrixTag;
            matrix[5] = matrix[10] = matrix[15] = 0x3f800000;
            float bias = 0.25f;
            auto fence = step.split ? [device newFence] : nil;
            for (unsigned i=0;i<step.passes;++i) {
                auto enc = [command renderCommandEncoderWithDescriptor:p];
                CHECK(enc);
                if (fence && i) [enc waitForFence:fence beforeStages:MTLRenderStageVertex];
                [enc setRenderPipelineState:state];
                [enc setVertexBytes:vertices length:sizeof(vertices) atIndex:0];
                [enc setVertexBytes:matrix length:sizeof(matrix) atIndex:2];
                [enc setFragmentBytes:&bias length:sizeof(bias) atIndex:19];
                for (unsigned j=0; j<c.draws; ++j) {
                    if (j && (!automatic || step.shape == Shape::Clipped))
                        [enc setScissorRect:MTLScissorRect{j*8,j*4,256,128}];
                    if (j && step.shape == Shape::Layers && c.draws > 2)
                        [enc setScissorRect:MTLScissorRect{j*64,j*128,td.width-128*j,td.height-256*j}];
                    if (j < c.strips) [enc drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
                    else [enc drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                }
                if (fence && i+1<step.passes) [enc updateFence:fence afterStages:MTLRenderStageFragment];
                [enc endEncoding];
            }
            c.rejectPermissions = step.rejectPermissions;
            c.allocationError = step.error;
            [command commit];
            [command waitUntilCompleted];
            CHECK(!c.rejectPermissions);
            if (step.error == kIOReturnBadMessageID) {
                NSError *cause = command.error.userInfo[NSUnderlyingErrorKey];
                CHECK(command.status == MTLCommandBufferStatusError && cause.code == step.error);
                CHECK(!command.submittedFence && events.submissions == expected && events.waits == expected);
                continue;
            }
            if (command.error && c.feedback == Feedback::Good)
                std::fprintf(stderr,"%s\n",command.error.description.UTF8String);
            expected += step.split ? step.passes : 1;
            CHECK(command.submittedFence == expected && events.waits == expected);
            CHECK(c.leases.size()==(!c.plan.pipes || step.error ? 0 : step.capacity ? step.capacity : step.passes));
            // These passes LOAD the old attachments. A second execution
            // would blend the result again. Check no extra IB was sent.
            CHECK(events.submissions == expected);
            CHECK(command.status == (c.feedback == Feedback::Good ?
                                     MTLCommandBufferStatusCompleted : MTLCommandBufferStatusError));
            if (c.feedback == Feedback::Overflow || c.feedback == Feedback::DualOverflow) {
                NSError *cause = command.error.userInfo[NSUnderlyingErrorKey];
                CHECK(cause.code == kIOReturnOverrun);
            }
            CHECK((session->binnedFence()==command.submittedFence) ==
                  (!panel && step.mode!=Mode::Sysmem && c.feedback==Feedback::Good && !step.error));
            if (c.feedback == Feedback::Overflow || c.feedback == Feedback::DualOverflow)
                pitch.draw = 2*(pitch.draw-v::pad)+v::pad;
            if (c.feedback == Feedback::DualOverflow) pitch.primitive = 2*(pitch.primitive-v::pad)+v::pad;
        }
        std::puts("PASS VSC command/scratch mismatches rejected, 3 memory pressure cases rendered all tiles");
        std::printf("VSC invalid ranges rejected=%u\n",c.rejected);
    }
    CHECK(events.waitForClose());
    CHECK(events.closes == 1 && events.allocations == events.frees + events.abandoned && events.abandoned);
    std::puts("PASS VSC distinct per-pass scratch, bounded fallback, prefix fences, independent overflow and guards");
    std::puts("PASS serial VSC IB2 host encoding, growth, overflow and guard quarantine");
}
