// SPDX-License-Identifier: BSD-2-Clause-Patent
- (id<MTL4CommandBuffer>)commandBuffer { return (id)_buffer; }
- (void)barrierAfterEncoderStages:(MTLStages)after beforeEncoderStages:(MTLStages)before
                visibilityOptions:(MTL4VisibilityOptions)options
{
    [self active];
    validateBarrier4(after,before,options,self.supportedStages);
    _barrier=YES;
}
- (void)barrierAfterQueueStages:(MTLStages)after beforeStages:(MTLStages)before
              visibilityOptions:(MTL4VisibilityOptions)options
{
    [self active];
    validateBarrier4(after,before,options);
    _barrier=YES;
}
- (void)barrierAfterStages:(MTLStages)after beforeQueueStages:(MTLStages)before
         visibilityOptions:(MTL4VisibilityOptions)options
{
    [self active];
    validateBarrier4(after,before,options);
    [_buffer emit:^(xMetalCommandBuffer *cmd,NSSet *,Metal4Replay &) {
        auto encoder=[cmd blitCommandEncoder];
        [cmd recordQueueBarrier];
        [encoder endEncoding];
    }];
    _barrier=NO;
}
- (void)updateFence:(id<MTLFence>)fence afterEncoderStages:(MTLStages)stages
{
    validateFence4(fence,_device,stages,self.supportedStages);
    [self emitBlit:^(xMetalBlitCommandEncoder *e) { [e updateFence:(id)fence]; }];
}
- (void)waitForFence:(id<MTLFence>)fence beforeEncoderStages:(MTLStages)stages
{
    validateFence4(fence,_device,stages,self.supportedStages);
    [self emitBlit:^(xMetalBlitCommandEncoder *e) { [e waitForFence:(id)fence]; }];
}
- (void)insertDebugSignpost:(NSString *)name
{
    require4(name!=nil,@"Missing debug signpost");
    NSString *text=[name copy];
    [self emitBlit:^(xMetalBlitCommandEncoder *e) { [e insertDebugSignpost:text]; }];
}
- (void)pushDebugGroup:(NSString *)name
{
    [self active];
    require4(name!=nil,@"Missing debug group name");
    NSString *text=[name copy];
    [_buffer emit:^(xMetalCommandBuffer *cmd,NSSet *,Metal4Replay &) { [cmd pushDebugGroup:text]; }];
    ++_groups;
}
- (void)popDebugGroup
{
    [self active];
    require4(_groups,@"Missing debug group");
    [_buffer emit:^(xMetalCommandBuffer *cmd,NSSet *,Metal4Replay &) { [cmd popDebugGroup]; }];
    --_groups;
}
- (void)endEncoding
{
    [self active];
    require4(!_groups,@"Unclosed debug group");
    [_buffer endEncoder];
    _buffer=nil;
}
