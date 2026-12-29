// SPDX-License-Identifier: BSD-2-Clause-Patent
- (BOOL)isDrawable { return _drawable; }
- (void)makeAliasable
{
    if (!self.buffer && !self.parentTexture && _storage) [_storage makeAliasable];
}
- (MTLPurgeableState)setPurgeableState:(MTLPurgeableState)state
{
    return _storage ? [_storage setPurgeableState:state] : MTLPurgeableStateEmpty;
}
- (kern_return_t)setOwnerWithIdentity:(task_id_token_t)token
{
    return _storage ? [_storage setOwnerWithIdentity:token] : KERN_NOT_SUPPORTED;
}
