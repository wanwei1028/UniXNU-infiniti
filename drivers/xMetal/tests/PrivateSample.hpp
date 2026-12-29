// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import "../RecordedWork.hpp"
#include "HostChannel.hpp"
#include "A840Context.hpp"
#include "A840Texture.hpp"
#include <xMetal/tests/A8xxRenderOracle.hpp>

namespace xmetal::driver::test {
struct PrivateSample {
    a8xx::ImageView view{};
    unsigned source = 0;
    bool clearing = false, batched = false;

    xMetalTexture *render(HostChannel &host, xMetalDevice *d, xMetalCommandQueue *q, bool bgra,
                          unsigned width = 256, unsigned height = 128, bool ca = false)
    {
        using namespace a8xx;
        auto td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:
            bgra ? MTLPixelFormatBGRA8Unorm : MTLPixelFormatRGBA8Unorm width:width height:height mipmapped:NO];
        td.storageMode = MTLStorageModePrivate;
        td.allowGPUOptimizedContents = YES;
        td.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        const bool half = ca && !bgra;
        if (half) td.pixelFormat = MTLPixelFormatRGBA16Float;
        if (ca) td.usage = MTLTextureUsage(0x10005);
        auto invalid = [&](auto change) {
            MTLTextureDescriptor *bad = [td copy];
            change(bad);
            CHECK(![d newTextureWithDescriptor:bad]);
        };
        invalid([](auto *t) { t.pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB; t.usage |= MTLTextureUsageShaderWrite; });
        invalid([](auto *t) { t.pixelFormat = MTLPixelFormatBGRA10_XR; });
        invalid([](auto *t) { t.allowGPUOptimizedContents = NO; });
        for (const auto format : {MTLPixelFormatDepth32Float, MTLPixelFormatDepth16Unorm}) {
            MTLTextureDescriptor *depth = [td copy];
            depth.pixelFormat = format;
            auto sampledDepth = [d newTextureWithDescriptor:depth];
            if (ca) {
                CHECK(!sampledDepth);
            } else {
                CHECK(sampledDepth && sampledDepth.pixelFormat == format && sampledDepth.usage == td.usage);
                const unsigned depthBo = host.events.allocations;
                auto &dbo = host.bo(depthBo);
                const auto a8Fmt = format == MTLPixelFormatDepth32Float ? Format::Depth32Float : Format::Depth16Unorm;
                ImageSpec dspec{a8Fmt, Placement::PreferCompressed, width, height, Depth | Sampled};
                ImageView dview{};
                CHECK(bindImage(dspec, dbo.va, dbo.bytes, dview));
                const bool expectUbwc = uint64_t(width) * height >= 4096u;
                CHECK(dview.layout.compressed == expectUbwc);
                CHECK(expectUbwc ? (dview.metadata == dbo.va && dview.pixels > dbo.va)
                                 : (!dview.metadata && dview.pixels == dbo.va));
                CHECK(dview.layout.rowBytes == sampledDepth.bytesPerRow);
                CHECK(dview.sampled[0] || dview.sampled[1] || dview.sampled[2]);
                if (expectUbwc) {
                    const uint64_t flagAddr = (dview.sampled[4] & ~0x3fu) | (uint64_t(dview.sampled[5] & 0x1ffffu) << 32);
                    CHECK((dview.sampled[4] & 4u) && flagAddr == dview.metadata && dview.flagPitch != 0);
                }
                const auto airFmt = format == MTLPixelFormatDepth32Float
                    ? air::TextureFormat::Depth32Float : air::TextureFormat::Depth16Unorm;
                const air::TextureBinding dbind{0, airFmt, 1, width, height, 1, 1, 1,
                    depthBo, dbo.va, dbo.bytes, 0, sampledDepth.bytesPerRow, false};
                uint32_t dwords[16]{};
                CHECK(sm8850gpu::compute::texture_detail::fragmentView(dwords, dbind, dview.layout.bytes, true));
                CHECK(!sm8850gpu::compute::texture_detail::fragmentView(dwords, dbind, dview.layout.bytes - 1, true));
            }
            depth.usage |= MTLTextureUsageShaderWrite;
            CHECK(![d newTextureWithDescriptor:depth]);
        }
        if (!ca) {
            MTLTextureDescriptor *smallDepth = [td copy];
            smallDepth.pixelFormat = MTLPixelFormatDepth32Float;
            smallDepth.width = 32;
            smallDepth.height = 32;
            auto smallTex = [d newTextureWithDescriptor:smallDepth];
            CHECK(smallTex);
            auto &sbo = host.bo(host.events.allocations);
            ImageView sview{};
            ImageSpec sspec{Format::Depth32Float, Placement::PreferCompressed, 32, 32, Depth | Sampled};
            CHECK(bindImage(sspec, sbo.va, sbo.bytes, sview) && !sview.layout.compressed && !sview.metadata);
        }
        invalid([](auto *t) { t.sampleCount = 8; t.textureType = MTLTextureType2DMultisample; });
        if (ca) {
            invalid([](auto *t) { t.sampleCount = 4; t.textureType = MTLTextureType2DMultisample; });
            invalid([](auto *t) { t.usage = MTLTextureUsage(0x20005); });
            invalid([](auto *t) { t.usage = MTLTextureUsage(0x30005); });
            invalid([](auto *t) { t.usage = MTLTextureUsage(0x10001); });
            invalid([](auto *t) { t.pixelFormat = MTLPixelFormatBGRA8Unorm_sRGB; });
            invalid([](auto *t) { t.storageMode = MTLStorageModeShared; });
            invalid([](auto *t) { t.pixelFormat = MTLPixelFormatRGBA8Unorm; });
            invalid([](auto *t) { t.mipmapLevelCount = 2; });
        }
        const auto maps = host.events.maps;
        auto texture = [d newTextureWithDescriptor:td];
        CHECK(texture && !texture.buffer && texture.storageMode == MTLStorageModePrivate && texture.usage == td.usage);
        source = host.events.allocations;
        auto &bo = host.bo(source);
        CHECK(!bo.leased && !bo.mapped && maps == host.events.maps);
        ImageSpec spec{half ? Format::RGBA16Float : bgra ? Format::BGRA8Unorm : Format::RGBA8Unorm, Placement::PreferCompressed,
                       width, height, Color | Sampled};
        CHECK(bindImage(spec,bo.va,bo.bytes,view) && view.layout.compressed && view.metadata == bo.va);
        CHECK(view.pixels > bo.va && view.layout.rowBytes == texture.bytesPerRow);
        const air::TextureBinding binding{0,half ? air::TextureFormat::RGBA16Float : bgra ? air::TextureFormat::BGRA8Unorm : air::TextureFormat::RGBA8Unorm,
            1,width,height,1,1,1,source,bo.va,bo.bytes,0,texture.bytesPerRow,false};
        auto valid = [&](air::TextureBinding b, uint64_t size) {
            uint32_t words[16]{};
            return sm8850gpu::compute::texture_detail::fragmentView(words,b,size,true);
        };
        const auto length = view.layout.bytes;
        CHECK(valid(binding,length) && !valid(binding,length-1));
        auto bad = binding;
        bad.linear2D = true;
        CHECK(!valid(bad,length));
        bad = binding; bad.bytesPerRow += 64;
        CHECK(!valid(bad,length));
        bad = binding; bad.offset = 64;
        CHECK(!valid(bad,length));
        bad = binding;
        for (unsigned usage : {0u, 2u, 5u, 7u}) {
            bad.usage = usage;
            CHECK(!valid(bad,length));
        }
        auto writable = binding;
        writable.usage = 3;
        spec.usage = Storage | Sampled;
        ImageView storage{};
        CHECK(bindImage(spec,bo.va,bo.bytes,storage));
        CHECK(storage.layout.compressed && storage.metadata == view.metadata && storage.pixels == view.pixels);
        std::array<uint32_t,16> words{};
        CHECK(sm8850gpu::compute::texture_detail::fragmentView(words.data(),writable,length,true));
        CHECK(words == storage.sampled && !valid(writable,length-1));
        writable.chain.uncompressedPrivate = true;
        CHECK(!valid(writable,length));
        auto cmd = [q commandBuffer];
        clear(cmd,texture);
        clearing = true;
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(!clearing && cmd.status == MTLCommandBufferStatusCompleted && cmd.submittedFence);
        return texture;
    }

    void clear(xMetalCommandBuffer *cmd, xMetalTexture *texture, bool partial = false)
    {
        auto pass = [xMetalRenderPassDescriptor new];
        pass.colorTexture = texture;
        pass.loadAction = MTLLoadActionClear;
        pass.storeAction = MTLStoreActionStore;
        pass.clearColor = MTLClearColorMake(0.25,0.5,0.75,1);
        if (partial) pass.renderArea = MTLRegionMake2D(0,0,64,32);
        auto encoder = [cmd renderCommandEncoderWithDescriptor:pass];
        CHECK(encoder);
        [encoder endEncoding];
    }

    IOReturn verifyStore(HostChannel &host)
    {
        const auto &ib = host.ib;
        auto &bo = host.bo(ib.handle);
        const auto *words = static_cast<const uint32_t *>(bo.data);
        constexpr auto prefix = sm8850gpu::context::commonWords;
        a8xx_test::PassTrace pass{};
        CHECK(host.busy && host.batch.buffer_count == 1u+batched && ib.bytes <= bo.bytes && ib.bytes > prefix*4);
        CHECK(pass.decode(words+prefix,ib.bytes/4-prefix) && !pass.loads && !pass.jumps &&
              pass.clears && pass.clears == pass.stores && pass.compressed == pass.stores);
        for (auto &op : pass.transfers)
            if (!(op.operation & 3)) CHECK(op.base == view.pixels);
        CHECK(pass.resolveClean && pass.cacheClean && pass.waits);
        if (batched) {
            const auto &next = host.batch.buffers[1];
            const auto *start = static_cast<const uint32_t *>(host.bo(next.handle).data);
            CHECK(next.bytes >= prefix*4 && next.handle != ib.handle);
            const uint32_t invalidate[] = {sm8850gpu::pkt7(0x46,1),0x21,
                sm8850gpu::pkt7(0x46,1),0x20,sm8850gpu::pkt7(0x46,1),0x19,
                sm8850gpu::pkt7(0x46,1),0x18,sm8850gpu::pkt7(0x46,1),0x28,
                sm8850gpu::pkt7(0x46,1),0x33,sm8850gpu::cpWaitForIdle};
            CHECK(std::search(start,start+prefix,std::begin(invalidate),std::end(invalidate)) != start+prefix);
            return kIOReturnSuccess;
        }
        clearing = host.busy = false;
        ++host.events.waits;
        return kIOReturnSuccess;
    }
};
}
