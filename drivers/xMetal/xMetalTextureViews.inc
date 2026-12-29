// SPDX-License-Identifier: BSD-2-Clause-Patent
// Included in the xMetalTexture implementation. 2D views preserve
// the native storage, offsets, pitch, usage and immediate parent identity.
static constexpr bool isUnormSRGB(MTLPixelFormat format)
{
    return format == MTLPixelFormatR8Unorm_sRGB || format == MTLPixelFormatRG8Unorm_sRGB ||
           format == MTLPixelFormatRGBA8Unorm_sRGB || format == MTLPixelFormatBGRA8Unorm_sRGB;
}

static constexpr bool unormColorSpacePair(MTLPixelFormat a, MTLPixelFormat b)
{
    return (isUnormSRGB(a) && pairedColor(a) == b) || (isUnormSRGB(b) && pairedColor(b) == a);
}

+ (BOOL)format:(MTLPixelFormat)parentFmt compatibleWith:(MTLPixelFormat)targetFmt
       storage:(MTLStorageMode)mode optimized:(BOOL)optimized
{
    if (targetFmt == parentFmt || unormColorSpacePair(parentFmt, targetFmt)) return YES;
    switch (parentFmt) {
    case MTLPixelFormatR8Unorm:
        return targetFmt == MTLPixelFormatA8Unorm || targetFmt == MTLPixelFormatR8Snorm;
    case MTLPixelFormatA8Unorm:
        return targetFmt == MTLPixelFormatR8Unorm || targetFmt == MTLPixelFormatR8Snorm;
    case MTLPixelFormatR8Unorm_sRGB:
        return targetFmt == MTLPixelFormatR8Snorm;
    case MTLPixelFormatR8Snorm:
        return targetFmt == MTLPixelFormatR8Unorm || targetFmt == MTLPixelFormatA8Unorm ||
               targetFmt == MTLPixelFormatR8Unorm_sRGB;
    default:
        break;
    }
    if (mode != MTLStorageModeShared && optimized) return NO;
    switch (parentFmt) {
    case MTLPixelFormatR16Unorm:
        return targetFmt == MTLPixelFormatR16Float ||
               (mode == MTLStorageModeShared && targetFmt == MTLPixelFormatR16Uint);
    case MTLPixelFormatR16Float:
        return targetFmt == MTLPixelFormatR16Unorm ||
               (mode == MTLStorageModeShared && targetFmt == MTLPixelFormatR16Uint);
    case MTLPixelFormatR16Uint:
        return mode == MTLStorageModeShared &&
               (targetFmt == MTLPixelFormatR16Unorm || targetFmt == MTLPixelFormatR16Float);
    case MTLPixelFormatRG16Unorm:
        return targetFmt == MTLPixelFormatRG16Float || targetFmt == MTLPixelFormatRG16Uint;
    case MTLPixelFormatRG16Float:
        return targetFmt == MTLPixelFormatRG16Unorm || targetFmt == MTLPixelFormatRG16Uint;
    case MTLPixelFormatRG16Uint:
        return targetFmt == MTLPixelFormatRG16Unorm || targetFmt == MTLPixelFormatRG16Float;
    case MTLPixelFormatRGBA16Unorm:
        return targetFmt == MTLPixelFormatRGBA16Float;
    case MTLPixelFormatRGBA16Float:
        return targetFmt == MTLPixelFormatRGBA16Unorm;
    case MTLPixelFormatRG32Float:
        return targetFmt == MTLPixelFormatRG32Uint;
    case MTLPixelFormatRG32Uint:
        return targetFmt == MTLPixelFormatRG32Float;
    default:
        return NO;
    }
}
- (BOOL)compatibleViewFormat:(MTLPixelFormat)format
{
    const bool linearMip = (self.mipRoot.usage & MTLTextureUsageShaderWrite) != 0;
    return [xMetalTexture format:_pixelFormat compatibleWith:format
                         storage:self.storageMode optimized:_allowGPUOptimizedContents && !linearMip];
}
- (id)rootResource
{
    if (_parentTexture) return _parentTexture;
    return self.buffer;
}
- (instancetype)initWithParentTexture:(xMetalTexture *)parent format:(MTLPixelFormat)format
                          textureType:(MTLTextureType)type levels:(NSRange)levels
                               slices:(NSRange)slices swizzle:(MTLTextureSwizzleChannels)swizzle
{
    if (!(self = [super init])) return nil;
    const bool stencilView = object_getClass(parent) == xMetalTexture.class &&
        parent.storageMode == MTLStorageModePrivate && parent.sampleCount == 1 &&
        parent.pixelFormat == MTLPixelFormatDepth32Float_Stencil8 && format == MTLPixelFormatX32_Stencil8 &&
        (parent.usage & MTLTextureUsageShaderRead) && parent->_stencilBytes && parent->_stencilRowBytes;
    const bool cubeView = object_getClass(parent) == xMetalTexture.class && parent.backing &&
        parent.backing->privateLinearCube() && format == parent.pixelFormat &&
        (type == MTLTextureTypeCube || type == MTLTextureType2DArray || type == MTLTextureType2D);
    const bool privateOK = object_getClass(parent) == xMetalTexture.class &&
        parent.storageMode == MTLStorageModePrivate && parent.sampleCount == 1 &&
        type == MTLTextureType2D && parent->_textureType == MTLTextureType2D &&
        !slices.location && slices.length == 1 &&
        [parent compatibleViewFormat:format] &&
        ((parent.usage & (MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite)) != 0) &&
        ((parent.usage & MTLTextureUsageRenderTarget) || parent.mipRoot ||
         (parent.mipmapLevelCount == 1 && swizzleColorFormat(parent.pixelFormat)));
    const bool memorylessOK = object_getClass(parent) == xMetalTexture.class &&
        parent.storageMode == MTLStorageModeMemoryless && parent.sampleCount == 1 &&
        type == MTLTextureType2D && parent->_textureType == MTLTextureType2D &&
        !slices.location && slices.length == 1 &&
        [parent compatibleViewFormat:format] &&
        (parent.usage & MTLTextureUsageRenderTarget) != 0 &&
        isIdentitySwizzle(swizzle);
    if (object_getClass(parent) != xMetalTexture.class || !parent->_storage || !parent->_bytesPerRow ||
        parent.isFramebufferOnly ||
        (parent.storageMode != MTLStorageModeShared && !stencilView && !privateOK && !cubeView && !memorylessOK))
        return nil;
    _parentTexture = parent;
    _storage = parent->_storage;
    _iosurface = parent->_iosurface;
    _textureType = type;
    _pixelFormat = format;
    _width = std::max(NSUInteger(1),parent->_width >> levels.location);
    _height = std::max(NSUInteger(1),parent->_height >> levels.location);
    _layers = type == MTLTextureType2DArray ? slices.length : type == MTLTextureTypeCubeArray ? slices.length/6 : 1;
    _mipRoot = stencilView ? nil : parent.mipRoot;
    _mipBase = stencilView ? 0 : uint8_t(parent.mipBase + levels.location);
    _mipCount = uint8_t(levels.length);
    _sliceBase = stencilView ? 0 : (parent->_sliceBase + slices.location);
    if (stencilView) {
        _usage = MTLTextureUsageShaderRead;
        _bytesPerRow = parent->_stencilRowBytes;
        _stencilOffset = parent->_stencilOffset;
        _stencilBytes = parent->_stencilBytes;
        _stencilRowBytes = parent->_stencilRowBytes;
        _bufferOffset = 0;
        _bufferBytesPerRow = 0;
    } else {
        MTLTextureUsage viewUsage = isIdentitySwizzle(swizzle)
            ? parent->_usage
            : ((parent->_usage & (MTLTextureUsageShaderRead | MTLTextureUsagePixelFormatView)) | MTLTextureUsageShaderRead);
        if (isUnormSRGB(format)) viewUsage &= ~MTLTextureUsageShaderWrite;
        _usage = viewUsage;
        NSUInteger offset;
        if (![parent mip:levels.location offset:&offset pitch:&_bytesPerRow]) return nil;
        if (_mipRoot && format != parent.pixelFormat && (_mipRoot.usage & MTLTextureUsageShaderWrite)) {
            NSUInteger viewOffset, viewPitch;
            if (![self mip:0 offset:&viewOffset pitch:&viewPitch] || viewOffset != offset ||
                viewPitch != _bytesPerRow) return nil;
        }
        _bufferOffset = parent->_bufferOffset;
        _bufferBytesPerRow = parent->_bufferBytesPerRow;
        if (_sliceBase || type == MTLTextureType2DArray || cubeTextureType(type)) {
            NSUInteger selfOffset = 0, selfPitch = 0;
            if (![self mip:0 offset:&selfOffset pitch:&selfPitch]) return nil;
            const auto block = xmetal::astcBlock(_pixelFormat);
            const NSUInteger rows = block ? block.rows(uint32_t(_height)) : _height;
            const auto layout = LinearSliceLayout::measure(selfPitch, rows);
            if (!layout.contains(_storage.length, selfOffset, 0, textureSlices(type,_layers))) return nil;
        }
    }
    _allowGPUOptimizedContents = parent->_allowGPUOptimizedContents;
    _compressionType = parent->_compressionType;
    _swizzle = swizzle;
    return self;
}
- (xMetalTexture *)newTextureViewWithPixelFormat:(MTLPixelFormat)format
{
    return [self newTextureViewWithPixelFormat:format textureType:_textureType
                                        levels:NSMakeRange(0, self.mipmapLevelCount)
                                        slices:NSMakeRange(0, textureSlices(_textureType,self.arrayLength))];
}
- (xMetalTexture *)newTextureViewWithPixelFormat:(MTLPixelFormat)format textureType:(MTLTextureType)type
                                         levels:(NSRange)levels slices:(NSRange)slices
{
    return [self newTextureViewWithPixelFormat:format textureType:type levels:levels
                                        slices:slices swizzle:_swizzle];
}
- (xMetalTexture *)newTextureViewWithPixelFormat:(MTLPixelFormat)format textureType:(MTLTextureType)type
                                         levels:(NSRange)levels slices:(NSRange)slices
                                        swizzle:(MTLTextureSwizzleChannels)swizzle
{
#if defined(XMETAL_DRIVER_BUNDLE) || defined(XMETAL_ICON_TRACE_TEST)
    if (type == MTLTextureType2D && _bufferBytesPerRow) traceLinearMask(format, _usage, swizzle, true);
#endif
    if (video420::planarFormat(_pixelFormat) || video420::planarFormat(format)) return nil;
    const bool stencilView = self.storageMode == MTLStorageModePrivate && self.sampleCount == 1 &&
        _pixelFormat == MTLPixelFormatDepth32Float_Stencil8 && format == MTLPixelFormatX32_Stencil8 &&
        (_usage & MTLTextureUsageShaderRead) && levels.location == 0 && levels.length == 1 &&
        slices.location == 0 && slices.length == 1 && type == MTLTextureType2D;
    // Linear/sRGB pairs share a texel layout and need no PixelFormatView usage.
    const bool formatOK = format == _pixelFormat || stencilView || unormColorSpacePair(_pixelFormat, format) ||
        ((_usage & MTLTextureUsagePixelFormatView) &&
         [self compatibleViewFormat:format]);
    const bool is2D = _textureType == MTLTextureType2D && type == MTLTextureType2D &&
        !slices.location && slices.length == 1;
    const bool linear = self.storageMode == MTLStorageModeShared || (self.backing && self.backing->privateLinearCube());
    const bool isArraySlice = _textureType == MTLTextureType2DArray &&
        linear && !self.mipRoot && !_bufferBytesPerRow &&
        (type == MTLTextureType2D || type == MTLTextureType2DArray) &&
        slices.length && slices.location < self.arrayLength &&
        slices.length <= self.arrayLength - slices.location &&
        (type != MTLTextureType2D || slices.length == 1);
    const auto faces=textureSlices(_textureType,self.arrayLength);
    const bool isCubeSlice = cubeTextureType(_textureType) && linear &&
        !self.mipRoot && !_bufferBytesPerRow && slices.length && slices.location<faces &&
        slices.length<=faces-slices.location &&
        ((type==MTLTextureType2D && slices.length==1) || type==MTLTextureType2DArray ||
         (cubeTextureType(type) && !(slices.location%6) && !(slices.length%6) &&
          (type==MTLTextureTypeCubeArray || slices.length==6)));
    const bool swizzleOK = isIdentitySwizzle(swizzle) ||
        (validSwizzleChannels(swizzle) && (type == MTLTextureType2D || type == MTLTextureType2DArray || cubeTextureType(type)) &&
         self.sampleCount == 1 && (_usage & MTLTextureUsageShaderRead) &&
         (swizzleColorFormat(format) || stencilView));
    auto rejectView = [&]() -> xMetalTexture * {
#if defined(XMETAL_DRIVER_BUNDLE)
        static std::atomic<unsigned> logged{0};
        if (logged.fetch_add(1, std::memory_order_relaxed) < 16) {
            os_log_error(OS_LOG_DEFAULT,
                "xMetal textureView nil parentFmt=%{public}lu targetFmt=%{public}lu type=%{public}lu "
                "parentType=%{public}lu levels=%{public}lu+%{public}lu/%{public}lu slices=%{public}lu+%{public}lu "
                "usage=%{public}lx storage=%{public}lu swizzle=%{public}u,%{public}u,%{public}u,%{public}u",
                (unsigned long)_pixelFormat, (unsigned long)format, (unsigned long)type,
                (unsigned long)_textureType, (unsigned long)levels.location, (unsigned long)levels.length,
                (unsigned long)self.mipmapLevelCount, (unsigned long)slices.location, (unsigned long)slices.length,
                (unsigned long)_usage, (unsigned long)self.storageMode,
                unsigned(swizzle.red), unsigned(swizzle.green), unsigned(swizzle.blue), unsigned(swizzle.alpha));
        }
#endif
        return nil;
    };
    if ((!is2D && !isArraySlice && !isCubeSlice) || !formatOK ||
        !levels.length || levels.location >= self.mipmapLevelCount ||
        levels.length > self.mipmapLevelCount - levels.location ||
        !swizzleOK) return rejectView();
    // Keep the exact Buffer object. Blit and render hazard validation must
    // recognize aliases even when the public texture wrappers differ.
    auto *view = [[xMetalTexture alloc] initWithParentTexture:self format:format textureType:type
                                                       levels:levels slices:slices swizzle:swizzle];
    return view ?: rejectView();
}
- (xMetalTexture *)newTextureViewWithDescriptor:(MTLTextureViewDescriptor *)descriptor
{
    const Class type = object_getClass([MTLTextureViewDescriptor new]);
    if (!type || object_getClass(descriptor) != type) return nil;
    MTLTextureViewDescriptor *view = [descriptor copy];
    if (object_getClass(view) != type || view == descriptor) return nil;
    if (@available(macOS 27.0, iOS 27.0, *)) {
        // Some OS framework builds expose the original view descriptor
        // without either of the newer LOD accessors.
        if ([view respondsToSelector:@selector(minLOD)]) {
            if (view.minLOD != 0.0f) return nil;
        } else if ([view respondsToSelector:@selector(setMinLOD:)]) return nil;
    }
    return [self newTextureViewWithPixelFormat:view.pixelFormat textureType:view.textureType
                                        levels:view.levelRange slices:view.sliceRange swizzle:view.swizzle];
}
