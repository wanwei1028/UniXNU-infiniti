// SPDX-License-Identifier: BSD-2-Clause-Patent
- (void)setFragmentTexture:(xMetalTexture *)texture atTextureIndex:(NSUInteger)index
               samplerState:(xMetalSamplerState *)sampler atSamplerIndex:(NSUInteger)slot
{
    [self setFragmentTexture:texture atIndex:index];
    [self setFragmentSamplerState:sampler atIndex:slot];
}
- (void)setVisibilityResultMode:(MTLVisibilityResultMode)mode offset:(NSUInteger)offset
{
    [self checkActive];
    if (mode == MTLVisibilityResultModeDisabled) {
        if (offset & 7) [_owner recordEncodeError:kIOReturnBadArgument source:"visibility-offset"];
        _visibility.reset();
        return;
    }
    auto buffer = _pass.visibilityBuffer;
    if (!buffer || (mode != MTLVisibilityResultModeBoolean && mode != MTLVisibilityResultModeCounting) ||
        (offset & 7) || offset > buffer.length || buffer.length - offset < 8 ||
        std::any_of(_visibilityQueries.begin(),_visibilityQueries.end(),
                    [&](const auto &q) { return q->offset == offset; })) {
        [_owner recordEncodeError:kIOReturnBadArgument source:"visibility-range"];
        return;
    }
    if (_childWork || _tiles || _visibilityQueries.size() >= xmetal::maxCommandOperations) {
        [_owner recordEncodeError:kIOReturnUnsupported source:"visibility-encoder"];
        return;
    }
    try {
        _visibility = std::make_shared<VisibilityQuery>(VisibilityQuery{
            buffer.backing,offset,mode == MTLVisibilityResultModeBoolean,bool(_pass.visibilityAccumulate)});
        _visibilityQueries.push_back(_visibility);
    } catch (const std::bad_alloc &) {
        [_owner recordEncoderError:kIOReturnNoMemory];
    }
}
