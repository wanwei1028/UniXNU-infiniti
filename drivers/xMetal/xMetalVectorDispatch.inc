// SPDX-License-Identifier: BSD-2-Clause-Patent
// A command owns the bindings as they were at dispatch time. Only the
// resources used by the active shader are part of that snapshot. A serial
// encoder can keep the previous pass's texture bound while reducing a buffer.
namespace {
struct VectorGrid {
    MTLSize groups, threads;
    NSUInteger constants, from, to, shared;
};

bool reductionView(xMetalTexture *texture,xmetal::a8xx::ImageSpec &spec)
{
    using namespace xmetal::a8xx;
    if (!texture || texture.textureType!=MTLTextureType2D || !texture.backing || texture.buffer ||
        texture.sampleCount!=1 || texture.mipmapLevelCount!=1 || !(shaderUsage(texture.usage)&1) ||
        texture.width>16384 || texture.height>16384 || texture.bytesPerRow>UINT32_MAX ||
        (texture.storageMode!=MTLStorageModeShared && texture.storageMode!=MTLStorageModePrivate)) return false;
    if (texture.mipRoot) spec=mipImage(texture);
    else {
        spec={colorImageFormat(texture.pixelFormat), Placement::Linear,
              uint32_t(texture.width),uint32_t(texture.height),Sampled};
        if (texture.storageMode==MTLStorageModePrivate) {
            spec.placement=texture.allowGPUOptimizedContents?Placement::PreferCompressed:Placement::Tiled;
            spec.usage|=Color;
        } else spec.rowBytes=uint32_t(texture.bytesPerRow);
    }
    spec.swizzle = sampledSwizzle(texture.swizzle);
    ImageLayout layout{};
    return spec.baseLevel<15 && texture.width==std::max(1u,spec.width>>spec.baseLevel) &&
           texture.height==std::max(1u,spec.height>>spec.baseLevel) && layoutImage(spec,layout) &&
           layout.rowBytes==texture.bytesPerRow && layout.bytes<=texture.backing->length();
}
}

@interface xMetalVectorDispatch : NSObject <xMetalRecordedWork>
- (instancetype)initWithState:(xMetalComputePipelineState *)state grid:(VectorGrid)grid
                     constants:(xMetalBuffer *)constants texture:(xMetalTexture *)texture
                        source:(xMetalBuffer *)src destination:(xMetalBuffer *)dst;
@property(nonatomic) BOOL inlineConstants;
@property(nonatomic) BOOL inlineSource;
@end

@implementation xMetalVectorDispatch {
    xMetalComputePipelineState *_state;
    VectorGrid _grid;
    xMetalTexture *_texture;
    xMetalBuffer *_constants, *_src, *_dst;
}
- (instancetype)initWithState:(xMetalComputePipelineState *)state grid:(VectorGrid)grid
                     constants:(xMetalBuffer *)constants texture:(xMetalTexture *)texture
                        source:(xMetalBuffer *)src destination:(xMetalBuffer *)dst
{
    if ((self=[super init])) {
        _state=state;
        _grid=grid;
        _constants=constants;
        _texture=texture;
        _src=src;
        _dst=dst;
    }
    return self;
}
- (xMetalResolveWork)borrowResources:(BorrowedResources &)bindings
{
    if (_inlineConstants) bindings.keepUpload(_constants);
    if (_inlineSource) bindings.keepUpload(_src);
    const auto state=bindings.pipeline(_state);
    const auto constants=bindings.bind(_constants), src=bindings.bind(_src), dst=bindings.bind(_dst);
    const auto texture=bindings.bind(_texture);
    const auto grid=_grid;
    return ^id<xMetalRecordedWork>(NSArray *objects) {
        return [[xMetalVectorDispatch alloc] initWithState:state(objects) grid:grid constants:constants(objects)
                                                  texture:texture(objects) source:src(objects) destination:dst(objects)];
    };
}
- (IOReturn)appendToBatch:(Session::Batch &)batch
{
    const auto *p=[_state programForThreads:_grid.threads];
    xmetal::a8xx::ImageSpec spec{};
    if (!p || !_constants.backing || !_dst.backing ||
        (p->vectorReduction()==air::VectorReduction::Texture2D ? !reductionView(_texture,spec) : !_src.backing))
        return kIOReturnBadArgument;
    const auto *src=_texture?_texture.backing:_src.backing;
    return NativeCompute::appendVector(batch,*p,*_constants.backing,_grid.constants,*src,_grid.from,
                                       *_dst.backing,_grid.to,spec,uint32_t(_grid.groups.width),
                                       uint32_t(_grid.groups.height),uint32_t(_grid.shared));
}
@end
