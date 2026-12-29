// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "NativeDraw.hpp"
#include "A840TransformedDraw.hpp"
#include <array>
#include <memory>

namespace xmetal::driver {
namespace geometry = sm8850gpu::graphics::transformed;
// Keep the payload and shared ownership in a single allocation. The
// concrete size class is selected by the encoder and stays immutable.
class InlineData {
    const uint8_t *const bytes_;
    const size_t length_;
protected:
    InlineData(const uint8_t *p, size_t n) : bytes_(p), length_(n) {}
public:
    InlineData(const InlineData &) = delete;
    InlineData &operator=(const InlineData &) = delete;
    const uint8_t *data() const { return bytes_; }
    size_t size() const { return length_; }
    bool empty() const { return !length_; }
};
using CapturedData = std::shared_ptr<const InlineData>;

// Inputs are copied from an immutable recording before commit. Only the
// Session is allowed to convert an owned Buffer into a hardware mapping.
struct NativeDraw::Transformed {
    struct Binding {
        const Buffer *buffer = nullptr;
        size_t offset = 0;
        CapturedData data{};
        uint32_t index = UINT32_MAX;
    };
    struct Surface {
        const Buffer *buffer = nullptr;
        uint32_t width = 0, height = 0, pitch = 0;
        air::TextureFormat format = air::TextureFormat::Invalid;
        uint32_t usage = 0;
        size_t offset = 0;
        uint32_t levels = 1;
        air::MipChain chain{};
        uint32_t layers=1;
        bool nullTexture=false;
        std::array<a8xx::Swizzle, 4> swizzle = a8xx::identitySwizzle;
    };
    geometry::VertexLayout layout{};
    std::array<Binding,geometry::maxAttributes> vertices{};
    std::array<Binding,geometry::maxUniforms> vs{}, fs{};
    std::array<Surface,geometry::maxTargets> targets{};
    Surface storage{}, packedStorage{};
    static constexpr unsigned maxSamples=air::InterpolatedLayout::maxSamples;
    static constexpr unsigned extraReadLimit=air::InterpolatedLayout::extraReadLimit;
    std::array<Binding,extraReadLimit> extraReads{};
    std::array<Binding,extraReadLimit> vertexExtra{};
    std::array<Surface,maxSamples> vertexSources{};
    std::array<sm8850gpu::draw::FragmentSampler,maxSamples> vertexSamplers{};
    std::array<Surface,maxSamples> sources{};
    std::array<sm8850gpu::draw::FragmentSampler,maxSamples> samplers{};
    struct GraphicsBank {
        std::vector<Surface> views;
        std::vector<sm8850gpu::draw::FragmentSampler> samplers;
    };
    std::array<std::shared_ptr<const GraphicsBank>,2> banks{};
    uint32_t first = 0, count = 0, bufferCount = 0, targetCount = 0;
    sm8850gpu::draw::Primitive primitive = sm8850gpu::draw::Primitive::Triangles;
    RenderToken scope{};
    std::optional<a8xx::Rect> scissor{};
    a8xx::DepthStencil tests{};
    RasterState raster{};
    a8xx::BlendState blend{};
    uint32_t instanceCount = 1;
    uint32_t baseInstance = 0, indexWidth = 0;
    std::optional<std::array<uint16_t,4>> triangleFactors{};
    int32_t baseVertex = 0;
    Binding indices{}, lookup{}, byteBuffer{};
    Binding vertexLookup{}, vertexBytes{};
    a8xx::ColorSlots colors{};
    bool inPassBarrier = false;
    QueryToken query{};
};
} // namespace xmetal::driver
