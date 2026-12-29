// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../System/DeviceContract.hpp"
#import "../System/DeviceProfile.hpp"
#import "../System/Drawable.hpp"
#include "../System/Raster.hpp"
#include <cassert>

static void raster()
{
    using namespace xmetal::driver;
    using namespace sm8850gpu::draw;
    constexpr xmetal::a8xx::Extent size{1272,2772};
    Commands c{};
    Draw d{};
    d.width = size.width;
    d.height = size.height;
    detail::Writer writer{c};
    detail::raster(writer,d);
    RasterState r;
    RasterWords words;
    assert(!r.dynamic() && r.emit(size,words));
    assert(!writer.failed && std::equal(words.begin(),words.begin()+19,c.commands.begin()));
    assert(words[20] == 0x2014 && words[22] == 0xe0 && words[34] == 3);
    assert(!r.viewport(NAN,0,1,1,0,1,size) && !r.viewport(0,0,0,1,0,1,size));
    assert(!r.viewport(0,0,1,1,-1,1,size) && !r.viewport(0,0,1,1,0,2,size));
    assert(!r.viewport(0,0,16385,2,0,1,size) && !r.viewport(0,0,1e-50,1,0,1,size));
    assert(r.viewport(8.25,10,40.25,21,.75,.25,size) && r.dynamic());
    assert(r.viewport(0,0,d.width,d.height,0,1,size) && !r.dynamic());
    assert(r.viewport(8.25,10,40.25,21,.75,.25,size));
    r.cull = 2;
    r.ccw = r.clamp = r.lines = true;
    r.bias = 5; r.slope = .5; r.limit = 16;
    assert(r.emit(size,words));
    using detail::bits;
    assert(words[1] == bits(28.375) && words[2] == bits(20.125));
    assert(words[3] == bits(20.5) && words[4] == bits(-10.5));
    assert(words[5] == bits(.75) && words[6] == bits(-.5));
    assert(words[8] == (8|(10<<16)) && words[9] == (48|(30<<16)));
    assert(words[11] == bits(.25) && words[12] == bits(.75));
    assert(words[20] == 0x2812 && words[22] == 0xe6 && words[34] == 2);
    assert(words[24] == bits(.5) && words[25] == bits(5) && words[26] == bits(16));
    r.slope = INFINITY;
    assert(!r.emit(size,words));
    puts("PASS A840 viewport, depth clamp, culling, wireframe and bias packets");
}

@protocol RequiredBase <NSObject>
- (NSUInteger)size;
@end
@protocol RequiredDevice <RequiredBase>
- (id)submit:(uint32_t)index;
@end

@interface Sample : NSObject {
@public
    struct {
        uint32_t maxTextureHeight2D, maxColorAttachments, maxFramebufferStorageBits, maxVertexAttributes;
        uint32_t maxVertexBuffers, maxVertexInlineDataSize, maxInterpolants, maxInterpolatedComponents;
        uint32_t maxFragmentBuffers, maxFragmentInlineDataSize, maxFragmentTextures, maxFragmentSamplers;
        uint32_t maxComputeBuffers, maxComputeTextures, maxComputeInlineDataSize, maxTotalComputeThreadsPerThreadgroup;
        uint32_t maxComputeThreadgroupMemory, maxTextureWidth2D, maxTextureLayers, maxViewportCount;
        uint32_t maxVertexAmplificationCount, maxVertexAmplificationFactor, minBufferNoCopyAlignmentBytes;
        uint32_t minConstantBufferAlignmentBytes, linearTextureAlignmentBytes, iosurfaceTextureAlignmentBytes;
        uint32_t maxIndirectBuffers, deviceLinearReadOnlyTextureAlignmentBytes;
        uint64_t maxBufferLength;
    } _limits;
    NSUInteger guard;
}
@end
@implementation Sample
- (NSUInteger)size { return 4; }
@end

@interface WrongArgument : Sample @end
@implementation WrongArgument
- (id)submit:(uint64_t)index { (void)index; return self; }
@end
@interface MissingBase : NSObject @end
@implementation MissingBase
- (id)submit:(uint32_t)index { (void)index; return self; }
@end
@interface Valid : Sample @end
@implementation Valid
- (id)submit:(uint32_t)index { (void)index; return self; }
@end

@protocol DisplayFramebuffer
- (void)setFramebufferOnly:(BOOL)value;
- (void)setRotation:(NSUInteger)value;
@end

int main()
{
    using namespace xmetal::driver;
    @autoreleasepool {
        auto texture = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                        width:256 height:128 mipmapped:NO];
        DrawableFlags flags;
        assert(!flags.read(nil) && flags.read([texture copy]) && !flags.drawable && !flags.framebufferOnly);
        for (auto format : {MTLPixelFormatRGBA16Float, MTLPixelFormatBGRA8Unorm}) {
            auto fb = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:1272 height:2772 mipmapped:NO];
            fb.storageMode = MTLStorageModeShared;
            auto display = (id<DisplayFramebuffer>)fb;
            [display setFramebufferOnly:YES];
            fb.usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget;
            assert(!flags.read(fb) && flags.read([fb copy],true) && flags.framebufferOnly && !flags.drawable);
            [display setRotation:3];
            assert(!flags.read(fb,true));
            [display setRotation:0];
            fb.usage |= MTLTextureUsageShaderWrite;
            assert(!flags.read(fb,true));
        }
        raster();
        Protocol *p = @protocol(RequiredDevice);
        assert(!contract::covers(Sample.class, p));
        assert(!contract::covers(WrongArgument.class, p));
        assert(!contract::covers(MissingBase.class, p));
        assert(!contract::covers(Valid.class, nil));
        assert(contract::covers(Valid.class, p));
        assert(!contract::complete(Valid.class, p));
        assert(class_addProtocol(Valid.class, p));
        assert(contract::complete(Valid.class, p));
        assert(contract::complete(Valid.class, @protocol(RequiredBase)));
        assert(!contract::complete(Sample.class, p));
        auto sample = [Valid new];
        sample->guard = 42;
        constexpr sm8850gpu::compute::Limits compute{256, 32, 1, 8192, 1024};
        assert(!profile::limits(sample, NSObject.class, 4096, compute));
        assert(!profile::limits(sample, Sample.class, 0, compute));
        assert(!profile::limits(sample, Sample.class, 4096, {}));
        assert(profile::limits(sample, Sample.class, 1ULL << 33, compute));
        const auto &d = sample->_limits;
        assert(d.maxColorAttachments == 8 && d.maxVertexAttributes == 8 && !d.maxIndirectBuffers);
        assert(d.maxTextureWidth2D == 16384 && d.maxTextureHeight2D == 16384);
        assert(d.minBufferNoCopyAlignmentBytes == uint32_t(getpagesize()));
        assert(d.deviceLinearReadOnlyTextureAlignmentBytes == 256);
        assert(d.linearTextureAlignmentBytes == 64 && d.iosurfaceTextureAlignmentBytes == 16);
        for (const uint32_t row : {5088u, 816u, 1632u, 288u, 160u})
            assert(row % d.iosurfaceTextureAlignmentBytes == 0 && row % d.linearTextureAlignmentBytes);
        assert(d.maxComputeThreadgroupMemory == 8192 && d.maxTotalComputeThreadsPerThreadgroup == 1024);
        assert(d.maxComputeInlineDataSize == 4096);
        assert(d.maxBufferLength == (1ULL << 33) && sample->guard == 42);
        puts("PASS driver profile, direct and inherited protocol checks, missing and mistyped selectors");
    }
}
