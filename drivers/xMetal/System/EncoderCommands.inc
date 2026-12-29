// SPDX-License-Identifier: BSD-2-Clause-Patent
- (BOOL)validRange:(NSRange)r capacity:(NSUInteger)n data:(const void *)p
{
    [self checkActive];
    if (r.location <= n && r.length <= n-r.location && (!r.length || p)) return YES;
    [_owner recordEncoderError:kIOReturnBadArgument];
    return NO;
}
- (void)barrierAfterQueueStages:(MTLStages)after beforeStages:(MTLStages)before
{
    [self checkActive];
    if ((after | before) & ~NSUInteger(MTLStageAll)) [_owner recordEncoderError:kIOReturnBadArgument];
    else if (after && before) [_owner recordQueueBarrier];
}
- (void)insertDebugSignpost:(NSString *)label
{
    [self checkActive];
    _signpost = [label copy];
    if (object_getClass(_owner)==xMetalCommandBuffer.class) [_owner recordSignpost:_signpost];
}
- (void)pushDebugGroup:(NSString *)name
{
    [self checkActive];
    if (!_debugGroups) _debugGroups = [NSMutableArray array];
    [_debugGroups addObject:[name copy]];
}
- (void)popDebugGroup
{
    [self checkActive];
    if (!_debugGroups.count) [_owner recordEncoderError:kIOReturnBadArgument];
    else [_debugGroups removeLastObject];
}
