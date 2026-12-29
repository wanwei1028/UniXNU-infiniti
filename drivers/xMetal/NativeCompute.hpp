// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "NativeSession.hpp"
#include "A840ImageLayout.hpp"
#include "A840SampledFragment.hpp"
#include "xMetalTextures.hpp"
#include <array>
#include <optional>

namespace xmetal::air { class Shader; struct StridedLayout; struct TileArguments; enum class TextureFormat : uint8_t; }

namespace xmetal::driver {
// Driver-private GOP pair. The presenter checks the offered dimensions.
// A recorder without an offer rechecks both leases against the exact lengths.
[[nodiscard]] bool encodedScanoutBuffers(const Buffer &, const Buffer &,
                                         uint32_t width = 0, uint32_t height = 0) noexcept;
[[nodiscard]] bool stridedScanoutBuffers(const Buffer &, const Buffer &,
                                         const air::StridedLayout &) noexcept;

// Only for unmodified output of the trusted xMetal compiler. The caller
// owns that object and both buffers through execute(), including the wait.
struct NativeCompute final {
    struct Uniform {
        const Buffer *buffer;
        uint64_t offset;
        uint32_t length;
    };
    using Uniforms = std::array<Uniform, 2>;
    struct TextureView {
        const Buffer *backing;
        air::TextureFormat format;
        uint32_t index, usage, width, height;
        uint64_t bytesPerRow;
        uint32_t levels=1;
        // A linear buffer view can start at offset zero, too.
        std::optional<uint64_t> bufferOffset{};
        std::array<a8xx::Swizzle, 4> swizzle = a8xx::identitySwizzle;
    };
    struct IndirectBufferView {
        const Buffer *backing = nullptr;
        uint64_t offset = 0;
        uint64_t bytes = 0;
        uint32_t index = UINT32_MAX;
    };
    struct IndirectSampleView {
        const Buffer *backing = nullptr;
        air::TextureFormat format{};
        uint32_t index = 0;
        uint32_t usage = 0;
        uint32_t width = 0, height = 0, layers = 1;
        uint64_t offset = 0;
        uint64_t bytesPerRow = 0;
        bool privateColor = false;
        bool bufferView = false;
        std::array<a8xx::Swizzle, 4> swizzle{};
    };
    struct IndirectStorageView {
        const Buffer *backing = nullptr;
        air::TextureFormat format{};
        uint32_t index = 0;
        uint32_t usage = 0;
        uint32_t width = 0, height = 0;
        uint64_t offset = 0;
        uint64_t bytesPerRow = 0;
    };
    struct IndirectDispatch {
        const IndirectBufferView *buffers = nullptr;
        uint32_t bufferCount = 0;
        const IndirectSampleView *samples = nullptr;
        uint32_t sampleCount = 0;
        const IndirectStorageView *storages = nullptr;
        uint32_t storageCount = 0;
        uint32_t groups[3]{};
        uint32_t threads[3]{};
        uint32_t imageblockExtent = 0;
    };
    struct GeneralBufferView {
        const Buffer *backing = nullptr;
        uint64_t offset = 0;
        uint64_t bytes = 0;
        uint32_t index = UINT32_MAX;
    };
    struct GeneralSampleView {
        const Buffer *backing = nullptr;
        air::TextureFormat format{};
        uint32_t index = 0;
        uint32_t usage = 0;
        uint32_t width = 0, height = 0, levels = 1, layers = 1;
        uint64_t offset = 0;
        uint64_t bytesPerRow = 0;
        bool privateColor = false;
        bool bufferView = false;
        air::MipChain chain{};
        std::array<a8xx::Swizzle, 4> swizzle{};
    };
    struct GeneralStorageView {
        const Buffer *backing = nullptr;
        air::TextureFormat format{};
        uint32_t index = 0;
        uint32_t usage = 0;
        uint32_t width = 0, height = 0;
        uint64_t offset = 0;
        uint64_t bytesPerRow = 0;
        bool privateColor = false;
        air::MipChain chain{};
        uint32_t layers = 1;
        uint32_t levels = 1;
    };
    struct GeneralSamplerView {
        sm8850gpu::draw::FragmentSampler sampler{};
    };
    struct GeneralDispatch {
        const GeneralBufferView *buffers = nullptr;
        uint32_t bufferCount = 0;
        const GeneralSampleView *samples = nullptr;
        uint32_t sampleCount = 0;
        const GeneralStorageView *storages = nullptr;
        uint32_t storageCount = 0;
        const GeneralSamplerView *samplers = nullptr;
        uint32_t samplerCount = 0;
        uint32_t groups[3]{};
        uint32_t threads[3]{};
        uint32_t gridSize[3]{};
        // Flattened in slot order. A nested slot starts with its read-only
        // parents, followed by its leaf records in row-major order. Only
        // leaf records enter the private GPU table.
        const GeneralBufferView *pointerTargets = nullptr;
        uint32_t pointerCount = 0;
    };
    [[nodiscard]] static bool supports(const air::Shader &);
    [[nodiscard]] static bool supportsTextures(const air::Shader &);
    [[nodiscard]] static bool supportsIndirect(const air::Shader &);
    [[nodiscard]] static bool supportsGeneral(const air::Shader &);
    [[nodiscard]] static IOReturn appendVector(
        Session::Batch &, const air::Shader &, const Buffer &constants, uint64_t constantOffset,
        const Buffer &source, uint64_t sourceOffset, const Buffer &destination, uint64_t destinationOffset,
        const a8xx::ImageSpec &, uint32_t groupsX, uint32_t groupsY, uint32_t sharedBytes);
    [[nodiscard]] static IOReturn executeTextures(
        Session &, const air::Shader &, const TextureView *, uint32_t count,
        uint32_t groupsX, uint32_t groupsY, uint64_t timeoutNs, Completion &, SubmissionNotice = {},
        uint32_t imageblockWidth = 0, uint32_t imageblockHeight = 0,
        const air::TileArguments *tileArguments = nullptr);
    [[nodiscard]] static IOReturn execute(
        Session &, const air::Shader &,
        const Buffer &source, uint64_t sourceOffset,
        const Buffer &destination, uint64_t destinationOffset,
        uint32_t groupsX, uint64_t timeoutNs, Completion &, SubmissionNotice = {});
    [[nodiscard]] static IOReturn append(
        Session::Batch &, const air::Shader &, const Buffer &source, uint64_t sourceOffset,
        const Buffer &destination, uint64_t destinationOffset, uint32_t groupsX);
    [[nodiscard]] static IOReturn appendGrid(
        Session::Batch &, const air::Shader &, const Buffer &source, uint64_t sourceOffset,
        const Buffer &destination, uint64_t destinationOffset, uint32_t groupsX,const Buffer *scene,
        const std::vector<const Buffer *> &children={});
    [[nodiscard]] static IOReturn appendTextures(
        Session::Batch &, const air::Shader &, const TextureView *, uint32_t count,
        uint32_t groupsX, uint32_t groupsY, uint32_t imageblockWidth = 0, uint32_t imageblockHeight = 0,
        const air::TileArguments *tileArguments = nullptr, Uniforms uniforms = {});
    [[nodiscard]] static IOReturn appendIndirect(
        Session::Batch &, std::shared_ptr<const ProgramSet>, const IndirectDispatch &);
    // The caller can transfer the sampled views backing GeneralDispatch
    // to avoid a second copy of a large table. Borrowed views are copied.
    [[nodiscard]] static IOReturn appendGeneral(
        Session::Batch &, std::shared_ptr<const ProgramSet>, const GeneralDispatch &,
        std::vector<GeneralSampleView> ownedSamples = {});
private:
    template<class Image, class Encode>
    static IOReturn prepare(Session::Staging &, NativeAdrenoAbiSubmitBuffer &,
                            const air::Shader &, Encode);
};
} // namespace xmetal::driver
