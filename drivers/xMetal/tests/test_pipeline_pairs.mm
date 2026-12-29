// SPDX-License-Identifier: BSD-2-Clause-Patent
// Test only. Enumerate whole-library links and compare the actual per-stage
// code objects referenced by an IB with fresh AIR compiles. A matching
// signature does not imply a particular client ever requests that pair.
#import "../xMetalRender.h"
#import "../System/LibraryFiles.h"
#include "../NativeTransformed.hpp"
#import "../RecordedWork.hpp"
#include "../NativePrograms.hpp"
#include "HostChannel.hpp"
#include <chrono>
#include <set>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
namespace air = xmetal::air;
@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
@interface xMetalRenderPipelineState (Testing)
- (BOOL)pinPrograms:(BorrowedResources::Programs &)programs;
@end
@interface xMetalLibrary (Testing)
- (const air::Library *)catalog;
@end

namespace {
struct Inspect final : Channel {
    HostChannel host;
    const air::Shader *v = nullptr, *f = nullptr;
    std::map<const air::Shader *,uint64_t> addresses;
    uint32_t maxWords = 0;
    explicit Inspect(Events &ev) : host(ev) {
        host.allowBatch = true;
        host.device.va_size = 64u << 20;
    }
    IOReturn map(uint32_t t, void **a, uint64_t *n) override { return host.map(t, a, n); }
    IOReturn unmap(uint32_t t, void *a) override { return host.unmap(t, a); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t bytes) override
    {
        if (method != NativeAdrenoMethodWaitFence) return host.call(method, in, n, out, bytes);
        NativeAdrenoAbiWaitFence req{};
        CHECK(n == sizeof(req) && in && !out && !bytes && host.busy && host.batch.buffer_count == 1);
        std::memcpy(&req, in, sizeof(req));
        CHECK(req.fence == host.events.submissions && req.timeout_ns >= 1000);
        const auto &ib = host.ib;
        CHECK(ib.bytes && !(ib.bytes % 4) && ib.bytes <= 4096);
        maxWords = std::max(maxWords,uint32_t(ib.bytes/4));
        auto stage = [&](const air::Shader *shader, unsigned reg) {
            CHECK(shader);
            auto &obj = host.program(ib, reg);
            const auto &binary = shader->binary();
            CHECK(obj.bytes >= binary.code_bytes && !std::memcmp(obj.data,binary.code,binary.code_bytes));
            const auto [it,added] = addresses.emplace(shader,obj.va);
            CHECK(added || it->second == obj.va);
        };
        stage(v,0xa81b);
        stage(f,0xa982);
        host.busy = false;
        ++host.events.waits;
        return kIOReturnSuccess;
    }
};

struct Entry {
    std::string name;
    std::unique_ptr<air::Shader> shader, direct;
};
struct Layout {
    MTLVertexDescriptor *descriptor = [MTLVertexDescriptor vertexDescriptor];
    geometry::VertexLayout slots{};
    unsigned binding = 0;
    explicit Layout(const air::InterpolatedLayout &v) {
        uint32_t mask = 0;
        for (auto &u : v.buffers) { CHECK(u.index < 31); mask |= 1u << u.index; }
        while (mask & (1u << binding)) ++binding;
        CHECK(binding < 31);
        uint32_t stride = 0;
        using AF = geometry::AttributeFormat;
        for (auto &a : v.attributes) {
            CHECK(a.index < 31 && slots.count < slots.attributes.size() && (a.lanes == 2 || a.lanes == 4));
            auto attr = descriptor.attributes[a.index];
            attr.bufferIndex = binding;
            attr.format = a.lanes == 2 ? MTLVertexFormatFloat2 : MTLVertexFormatFloat4;
            attr.offset = stride;
            slots.attributes[slots.count++] = {a.index,binding,stride,0,a.lanes == 2 ? AF::Float2 : AF::Float4};
            stride += a.lanes * 4;
        }
        for (unsigned i = 0; i < slots.count; ++i) slots.attributes[i].stride = stride;
        descriptor.layouts[binding].stride = stride;
    }
};

void checkPairs(Events &events, NSString *file, const char *cache=nullptr, bool warm=false)
{
    auto channel = std::make_unique<Inspect>(events);
    auto *trace = channel.get();
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(channel),session));
    auto d = [[xMetalDevice alloc] initWithSession:std::move(session)];
    NSError *err = nil;
    auto lib = [d newLibraryWithFile:file error:&err];
    auto q = [d newCommandQueue];
    auto storage = [d newBufferWithLength:2048 options:MTLResourceStorageModeShared];
    auto sampler = [d newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
    auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                           width:65 height:49 mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead;
    auto source = [d newTextureWithDescriptor:td];
    td.usage = MTLTextureUsageRenderTarget;
    auto a = [d newTextureWithDescriptor:td], b = [d newTextureWithDescriptor:td];
    CHECK(d && q && lib && !err && sampler && source && a && b && storage);
    std::unique_ptr<air::Library> reference;
    auto *catalog = lib.catalog;
    if (cache) {
        // Only this host test owns the unpublished device and catalog.
        CHECK(const_cast<air::Library *>(catalog)->enableGraphicsCache(cache));
        auto original = [NSData dataWithContentsOfFile:file];
        std::string reason;
        reference = air::Library::open(static_cast<const uint8_t *>(original.bytes),original.length,reason);
        CHECK(reference && reference.get() != catalog);
        catalog = reference.get();
    }
    std::vector<Entry> vert, frag;
    for (const auto &entry : catalog->entries()) {
        const auto stage = entry.stage;
        if (stage != air::Stage::Vertex && stage != air::Stage::Fragment) continue;
        std::string detail;
        auto shader = catalog->compile(d.chipID, entry.name, stage, 0, detail);
        if (!shader || !shader->interpolated().enabled()) continue;
        // Retain the v1 library as the candidate generator. Independently
        // compile each generic variant, matching only the path selected by
        // the PSO, without reading the bytes from the pipeline under test.
        auto direct = catalog->compileGraphics(d.chipID, entry.name, stage, {}, detail);
        (stage == air::Stage::Vertex ? vert : frag).push_back({entry.name,std::move(shader),std::move(direct)});
    }
    auto live = [NSMutableArray<xMetalRenderPipelineState *> array];
    unsigned candidates = 0, skips = 0, implicit = 0, explicitLod = 0, scalar = 0;
    unsigned vsCount = 0, directPairs = 0;
    std::chrono::nanoseconds pipelineTime{};
    std::set<std::string> fragments;
    for (const auto &v : vert) @autoreleasepool {
        Layout input(v.shader->interpolated());
        auto vertex = [lib newFunctionWithName:[NSString stringWithUTF8String:v.name.c_str()]];
        CHECK(vertex);
        bool used = false;
        for (const auto &f : frag) @autoreleasepool {
            if (!v.shader->connects(*f.shader)) continue;
            ++candidates;
            geometry::Pipeline state{};
            if (!geometry::link(*v.shader,*f.shader,input.slots,state)) { ++skips; continue; }
            auto fragment = [lib newFunctionWithName:[NSString stringWithUTF8String:f.name.c_str()]];
            auto pd = [MTLRenderPipelineDescriptor new];
            pd.vertexDescriptor = input.descriptor;
            for (unsigned i = 0; i < state.targetCount; ++i)
                pd.colorAttachments[i].pixelFormat = MTLPixelFormatRGBA8Unorm;
            const auto start=std::chrono::steady_clock::now();
            auto pipeline = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:vertex
                                                 fragmentFunction:fragment error:&err];
            pipelineTime+=std::chrono::steady_clock::now()-start;
            if (!pipeline || err) std::fprintf(stderr,"%s + %s failed: %s\n",v.name.c_str(),f.name.c_str(),
                                                err.description.UTF8String);
            CHECK(pipeline && !err);
            [live addObject:pipeline];
            const auto &layout = f.shader->interpolated();
            BorrowedResources::Programs stages;
            CHECK([pipeline pinPrograms:stages] && stages.size() == 2);
            trace->v = (stages[0]->directGraphics ? v.direct : v.shader).get();
            trace->f = (stages[1]->directGraphics ? f.direct : f.shader).get();
            CHECK(trace->v && trace->f && trace->v->connects(*trace->f));
            geometry::Pipeline actual{};
            CHECK(geometry::link(*trace->v,*trace->f,input.slots,actual) &&
                  actual.targetCount==state.targetCount && actual.sampled==state.sampled);
            directPairs += stages[0]->directGraphics && stages[1]->directGraphics;
            auto pass = [xMetalRenderPassDescriptor new];
            pass.loadAction = MTLLoadActionLoad;
            pass.storeAction = MTLStoreActionStore;
            pass.colorTexture = a;
            pass.secondaryColorTexture = state.targetCount == 2 ? b : nil;
            for (unsigned mode = 0; mode < 3; ++mode) @autoreleasepool {
                const bool invalid = mode == 2;
                auto cmd = mode == 1 ? [q commandBufferWithUnretainedReferences] : [q commandBuffer];
                auto e = [cmd renderCommandEncoderWithDescriptor:pass];
                CHECK(cmd && e);
                [e setRenderPipelineState:pipeline];
                [e setVertexBuffer:storage offset:0 atIndex:input.binding];
                alignas(16) uint8_t bytes[4096]{};
                for (const auto &u : v.shader->interpolated().buffers) {
                    CHECK(u.bytes && u.bytes <= sizeof(bytes));
                    [e setVertexBytes:bytes length:u.bytes atIndex:u.index];
                }
                if (state.sampled) {
                    [e setFragmentTexture:source atIndex:layout.textureIndex];
                    if (!layout.inlineSampler.enabled) [e setFragmentSamplerState:sampler atIndex:layout.samplerIndex];
                }
                for (const auto &u : layout.buffers) {
                    CHECK(u.bytes && u.bytes <= sizeof(bytes));
                    if (!mode && u.bytes == 2) ++scalar;
                    if (invalid && u.index == layout.levelBufferIndex) {
                        float level = 1;
                        CHECK(layout.levelOffset + sizeof(level) <= u.bytes);
                        std::memcpy(bytes+layout.levelOffset,&level,sizeof(level));
                    }
                    [e setFragmentBytes:bytes length:u.bytes atIndex:u.index];
                }
                if (invalid && layout.levelBufferIndex == UINT32_MAX)
                    [e setVertexBuffer:nil offset:0 atIndex:input.binding];
                [e drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:1 vertexCount:4];
                [e endEncoding];
                auto old = events;
                [cmd commit];
                [cmd waitUntilCompleted];
                if (invalid) {
                    CHECK(cmd.status == MTLCommandBufferStatusError && !cmd.submittedFence && cmd.error);
                    CHECK(events.submissions == old.submissions);
                } else {
                    if (cmd.error) std::fprintf(stderr,"%s + %s: %s\n",v.name.c_str(),f.name.c_str(),
                                                cmd.error.description.UTF8String);
                    CHECK(cmd.status == MTLCommandBufferStatusCompleted && cmd.submittedFence && !cmd.error);
                    CHECK(events.submissions == old.submissions+1);
                    CHECK(events.allocations == old.allocations+1+unsigned(state.sampled));
                }
            }
            used = true;
            fragments.insert(f.name);
            if (layout.inlineSampler.enabled) ++implicit;
            if (layout.levelBufferIndex != UINT32_MAX) ++explicitLod;
        }
        if (used) ++vsCount;
    }
    // This test uses the 24A446 system library. Never silently turn a
    // missing stage or fallback into a smaller, still passing denominator.
    CHECK(vsCount >= 12 && fragments.size() >= 38 && live.count >= 204);
    CHECK(implicit >= 72 && explicitLod >= 12 && scalar >= 74);
    CHECK(directPairs == live.count && !skips);
    if (cache) {
        const auto hits=lib.catalog->graphicsCacheHits();
        const size_t unique=vsCount+fragments.size();
        std::printf("QuartzCore PSO %s %u pairs, %llu/%zu stage hits, %lld us creation\n",
                    warm?"warm":"cold",directPairs,hits,unique,(long long)(pipelineTime.count()/1000));
        std::fflush(stdout);
        CHECK(hits==(warm?unique:0));
    }
    std::printf("Direct air2nir for both stages of %u pipelines\n",directPairs);
    CHECK(trace->addresses.size() == vsCount + fragments.size() && events.submissions == 2*live.count);
    std::printf("PASS %lu/%u links (%u incompatible), %u VS, %zu FS, %u inline samplers, %u explicit LOD, "
                "%u half scalars, %u host draws, max %u IB words, no A840 execution\n",
                (unsigned long)live.count,candidates,skips,vsCount,fragments.size(),implicit,explicitLod,scalar,
                events.submissions,trace->maxWords);
}
void checkVariants(Events &events, NSString *directory)
{
    auto channel = std::make_unique<Inspect>(events);
    auto *trace = channel.get();
    std::shared_ptr<Session> session;
    CHECK(!Session::open(std::move(channel),session));
    auto d = [[xMetalDevice alloc] initWithSession:std::move(session)];
    auto queue = [d newCommandQueue];
    NSError *err = nil;
    auto file = [directory stringByAppendingPathComponent:@"choices.metallib"];
    auto lib = [d newLibraryWithFile:file error:&err];
    CHECK(lib && queue && !err);
    auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm
                           width:19 height:13 mipmapped:NO];
    td.storageMode = MTLStorageModeShared;
    td.usage = MTLTextureUsageShaderRead;
    auto tex = [d newTextureWithDescriptor:td];
    auto sampler = [d newSamplerStateWithDescriptor:[MTLSamplerDescriptor new]];
    td.usage = MTLTextureUsageRenderTarget;
    auto pass = [xMetalRenderPassDescriptor new];
    pass.loadAction = MTLLoadActionLoad;
    pass.storeAction = MTLStoreActionStore;
    pass.colorTexture = [d newTextureWithDescriptor:td];
    pass.secondaryColorTexture = [d newTextureWithDescriptor:td];
    auto storage = [d newBufferWithLength:192 options:MTLResourceStorageModeShared];
    CHECK(sampler && tex && pass.colorTexture && pass.secondaryColorTexture && storage);
    auto programs = [NSMutableArray<xMetalRenderPipelineState *> array];
    std::vector<std::unique_ptr<air::Shader>> expected;
    auto values = [xMetalFunctionConstantValues new];
    for (NSString *name in @[@"inkFull", @"inkHalf", @"inkDrop"]) {
        const bool half = [name isEqualToString:@"inkHalf"], drop = [name isEqualToString:@"inkDrop"];
        for (unsigned bits = 0; bits < 4; ++bits) @autoreleasepool {
            bool include = bits & 2, warp = bits & 1;
            const unsigned mode = include && (!drop || warp) ? 1+unsigned(warp) : 0;
            [values setConstantValue:&include type:MTLDataTypeBool atIndex:17];
            [values setConstantValue:&warp type:MTLDataTypeBool withName:@"warpCoords"];
            auto v = [lib newFunctionWithName:name constantValues:values error:&err];
            CHECK(v && !err && !v.functionConstantsDictionary.count);
            [values reset];
            CHECK(v.vertexAttributes.count == 2+unsigned(include));
            for (MTLVertexAttribute *attr in v.vertexAttributes)
                CHECK(bool(attr.isActive) == (attr.attributeIndex != 8 || mode != 0));
            NSString *path = [directory stringByAppendingPathComponent:
                              [NSString stringWithFormat:@"%u.metallib",mode]];
            auto fixed = [d newLibraryWithFile:path error:&err];
            NSString *fn = half ? @"colorHalf" : @"colorFull";
            auto f = [fixed newFunctionWithName:fn];
            CHECK(fixed && !err && f);
            // Compile a separately built, fixed MSL pair as an oracle.
            std::string reason;
            auto vs = fixed.catalog->compile(d.chipID,half ? "inkHalf" : "inkFull",air::Stage::Vertex,0,reason);
            auto fs = fixed.catalog->compile(d.chipID,fn.UTF8String,air::Stage::Fragment,0,reason);
            CHECK(vs && fs);
            trace->v = vs.get();
            trace->f = fs.get();
            Layout input(vs->interpolated());
            expected.emplace_back(std::move(vs));
            expected.emplace_back(std::move(fs));
            if (include && !mode) {
                input.descriptor.attributes[8].format = MTLVertexFormatFloat2;
                input.descriptor.attributes[8].bufferIndex = 11;
                input.descriptor.layouts[11].stride = 8;
            }
            auto pd = [MTLRenderPipelineDescriptor new];
            pd.vertexDescriptor = input.descriptor;
            for (unsigned i = 0; i < 2; ++i) pd.colorAttachments[i].pixelFormat = MTLPixelFormatRGBA8Unorm;
            const auto initial = events.allocations;
            for (unsigned repeat = 0; repeat < 2; ++repeat) {
                auto p = [d newRenderPipelineStateWithDescriptor:pd vertexFunction:v fragmentFunction:f error:&err];
                if (!p || err) std::fprintf(stderr,"pipeline %s %u: %s\n",name.UTF8String,bits,
                                             err.description.UTF8String);
                CHECK(p && !err && events.allocations == initial+2);
                [programs addObject:p];
            }
            BorrowedResources::Programs current;
            CHECK([programs.lastObject pinPrograms:current] && current.size() == 2);
            for (unsigned i = 0; i < 2; ++i) if (current[i]->directGraphics) {
                const auto symbol = i ? fn.UTF8String : half ? "inkHalf" : "inkFull";
                auto fresh = fixed.catalog->compileGraphics(d.chipID, symbol,
                                   i ? air::Stage::Fragment : air::Stage::Vertex, {}, reason);
                CHECK(fresh && reason.empty());
                (i ? trace->f : trace->v) = fresh.get();
                expected[expected.size()-2+i] = std::move(fresh);
            }
            for (bool unretained : {false,true}) {
                auto cmd = unretained ? [queue commandBufferWithUnretainedReferences] : [queue commandBuffer];
                auto e = [cmd renderCommandEncoderWithDescriptor:pass];
                CHECK(e);
                [e setRenderPipelineState:programs.lastObject];
                [e setVertexBuffer:storage offset:0 atIndex:input.binding];
                alignas(16) uint8_t bytes[64]{};
                [e setVertexBytes:bytes length:64 atIndex:7];
                if (mode == 2) [e setVertexBytes:bytes length:32 atIndex:12];
                if (mode) {
                    [e setFragmentSamplerState:sampler atIndex:10];
                    [e setFragmentTexture:tex atIndex:4];
                }
                [e drawPrimitives:MTLPrimitiveTypeTriangle vertexStart:0 vertexCount:3];
                [e endEncoding];
                const auto old = events.allocations;
                [cmd commit];
                [cmd waitUntilCompleted];
                CHECK(cmd.status == MTLCommandBufferStatusCompleted && !cmd.error && cmd.submittedFence);
                CHECK(events.allocations == old+1+unsigned(mode!=0));
            }
        }
    }
    std::set<uint64_t> addresses;
    for (const auto &entry : trace->addresses) CHECK(addresses.insert(entry.second).second);
    CHECK(expected.size() == 24 && addresses.size() == 24 && events.submissions == 24);
    std::puts("PASS 12 specialized vertex programs, 24 host draws, isolated cache and inactive inputs");
}

}

int main(int argc,char **argv)
{
    if (argc==5 && !std::strcmp(argv[1],"--stages")) {
        Events events;
        CHECK(!std::strcmp(argv[4],"cold") || !std::strcmp(argv[4],"warm"));
        @autoreleasepool {
            checkPairs(events,[NSString stringWithUTF8String:argv[2]],argv[3],!std::strcmp(argv[4],"warm"));
        }
        CHECK(events.waitForClose());
        CHECK(events.closes==1 && events.maps==events.unmaps && events.allocations==events.frees);
        return 0;
    }
    if (argc != 2 && argc != 3) return 2;
    Events variants;
    @autoreleasepool { checkVariants(variants,[NSString stringWithUTF8String:argv[1]]); }
    CHECK(variants.waitForClose());
    CHECK(variants.closes == 1 && variants.maps == variants.unmaps && variants.allocations == variants.frees);
    if (argc == 3) {
        Events events;
        @autoreleasepool { checkPairs(events,[NSString stringWithUTF8String:argv[2]]); }
        CHECK(events.waitForClose());
        CHECK(events.closes == 1 && events.maps == events.unmaps && events.allocations == events.frees);
    }
}
