// SPDX-License-Identifier: BSD-2-Clause-Patent
- (void)setDepthTestMinBound:(float)minimum maxBound:(float)maximum
{
    [self checkActive];
    if (!(minimum>=0 && minimum<=maximum && maximum<=1)) {
        [_owner recordEncoderError:kIOReturnBadArgument];
        return;
    }
    _minBound=minimum;
    _maxBound=maximum;
}
- (void)setColorAttachmentMap:(MTLLogicalToPhysicalColorAttachmentMap *)mapping
{
    [self checkActive];
    if (!_pass.supportColorAttachmentMapping ||
        (mapping && object_getClass(mapping)!=MTLLogicalToPhysicalColorAttachmentMap.class)) {
        [_owner recordEncoderError:kIOReturnBadArgument];
        return;
    }
    _colorMap=[mapping copy];
}
- (BOOL)mapColors:(gpu::ColorSlots &)slots blend:(gpu::BlendState &)blend
{
    blend=_state.blend;
    if (!_state.inheritsColorMap) return YES;
    const auto &formats=_state.formats;
    if (!_colorMap) return formats==_formats;
    const auto original=blend.targets;
    unsigned seen=0,source=0;
    bool changed=false;
    for (unsigned logical=0;logical<formats.size();++logical) {
        if (!formats[logical]) continue;
        const auto physical=[_colorMap getPhysicalIndexForLogicalIndex:logical];
        if (physical>=formats.size() || (seen&(1u<<physical)) || formats[logical]!=_formats[physical]) return NO;
        const auto packed=_scope->colors.packed(physical);
        if (packed>=formats.size()) return NO;
        changed|=logical!=physical;
        seen|=1u<<physical;
        slots.mask|=1u<<logical;
        slots.order|=logical<<(3*packed);
        blend.targets[packed]=original[source++];
    }
    if (seen!=_scope->colors.mask || !slots.valid()) return NO;
    if (!changed) slots={};
    return YES;
}
