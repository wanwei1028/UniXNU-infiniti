// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "NativeSession.hpp"
#include <optional>
#include "A840RenderPass.hpp"
#include "A840ColorSlots.hpp"
#include "A840Depth.hpp"
#include "A840Blend.hpp"
#include "System/Raster.hpp"
#include "xMetalFragmentTexture.hpp"
namespace xmetal::air { class Shader; }

namespace xmetal::driver {
// An immutable token shared only by draws recorded on the same encoder.
// It contains no resource references, including for unretained recordings.
struct RenderScope {
    a8xx::Pass pass{};
    a8xx::ClearColors clear{};
    a8xx::ColorSlots colors{};
    bool planarStore=false;
    PassAttachments attachments{};
    std::array<const Buffer *, a8xx::maxColorTargets> colorBackings{};
    std::array<uint32_t, a8xx::maxColorTargets> colorRows{};
    float clearDepth = 1;
    uint8_t clearStencil = 0;
    bool sysmemEligibleClear = false;
    bool hasCachedPlan = false;
    a8xx::PassPlan cachedPlan{};
#if XMETAL_ESTIMATED_FRAGMENTS
    bool autoCoverage = false;
    // Four-vertex strips use clipped area as a traffic hint only. It never
    // changes render area, load/store masks or the original Metal scissor.
    uint64_t estimate(const std::optional<a8xx::Rect> &clip) const
    {
        if (!autoCoverage) return 0;
        const auto e = pass.size;
        const auto r = clip.value_or(a8xx::Rect{0,0,e.width,e.height});
        if (r.x >= e.width || r.y >= e.height || r.width > e.width-r.x || r.height > e.height-r.y)
            return 0;
        return uint64_t(r.width)*r.height;
    }
#endif
};
using RenderToken = std::shared_ptr<const RenderScope>;
// Inputs are immutable products of the device compiler. Per-pass resources
// remain owned by the recorded command through execution and the fence wait.
struct NativeDraw final {
    using Color = air::TextureFormat;
    struct Fragment {
        const Buffer *source = nullptr;
        const Buffer *levelBuffer = nullptr;
        size_t levelOffset = 0;
        uint32_t index = UINT32_MAX, levelIndex = UINT32_MAX;
        uint32_t width = 0, height = 0, usage = 0;
        uint64_t pitch = 0;
        air::TextureFormat format = air::TextureFormat::Invalid;
        air::FragmentLevel immediate{};
        size_t textureOffset = 0;
        std::array<a8xx::Swizzle, 4> swizzle = a8xx::identitySwizzle;
    };
    struct Transformed;
    struct Pass {
        const Buffer *vertices; // Null for a vertex ID draw without attributes.
        uint64_t offset;
        uint32_t first;
        const Buffer &color;
        uint32_t width, height, pitch;
        Color format;
        bool triangleStrip = false; // Four vertices, base vertex zero.
        Fragment fragment{};
        RenderToken scope{};
        std::optional<a8xx::Rect> scissor{};
        a8xx::DepthStencil tests{};
        RasterState raster{};
        a8xx::BlendState blend{};
        uint32_t triangleVertices=3;
        bool inPassBarrier = false;
        QueryToken query{};
    };
    [[nodiscard]] static bool supports(const air::Shader &vs, const air::Shader &fs);
    [[nodiscard]] static IOReturn execute(Session &, const air::Shader &vs,
        const air::Shader &fs, const Pass &, uint64_t timeoutNs, Completion &,
        SubmissionNotice = {});
    [[nodiscard]] static IOReturn copyImage(Session::Batch &, const Buffer &, const Buffer &,
        const a8xx::ImageSpec &, const a8xx::ImageSpec &, a8xx::Rect);
    [[nodiscard]] static IOReturn copyRegion(Session::Batch &, const Buffer &, const Buffer &,
        a8xx::ImageRegion, a8xx::ImageRegion);
    [[nodiscard]] static IOReturn copyLevels(Session::Batch &, const Buffer &, const Buffer &,
        a8xx::ImageSpec, a8xx::ImageSpec, uint32_t srcBase, uint32_t dstBase, uint32_t levelCount);
    [[nodiscard]] static IOReturn mipmaps(Session::Batch &, const Buffer &, const a8xx::ImageSpec &);
    [[nodiscard]] static IOReturn clear(Session::Batch &, const RenderToken &, const Buffer &, const Buffer *);
    [[nodiscard]] static IOReturn appendTransformed(Session::Batch &, const air::Shader &vs,
        const air::Shader &fs, const Transformed &);
    [[nodiscard]] static IOReturn appendTransformed(Session::Batch &, const air::Shader &vs,
        const air::Shader &fs, std::shared_ptr<const Transformed>);
    [[nodiscard]] static IOReturn append(Session::Batch &, const air::Shader &vs,
        const air::Shader &fs, const Pass &);
private:
    static IOReturn group(Session::Staging &, const Session::Batch::Item *, size_t,
                          NativeAdrenoAbiSubmitBuffer &);
};
} // namespace xmetal::driver
