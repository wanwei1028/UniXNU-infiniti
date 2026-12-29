// SPDX-License-Identifier: BSD-2-Clause-Patent
- (void)acceleration:(AccelOp)op source:(id<MTLAccelerationStructure>)source target:(id<MTLAccelerationStructure>)target
          descriptor:(MTL4AccelerationStructureDescriptor *)desc range:(MTL4BufferRange)range
              update:(MTLAccelerationStructureRefitOptions)options
{
    [self active];
    require4(!desc || [desc isKindOfClass:MTL4AccelerationStructureDescriptor.class],@"Invalid Metal 4 AS descriptor");
    auto snapshot=xmetal::bvh::snapshot(desc);
    BOOL barrier=_barrier;
    _hasAcceleration=YES;
    [_buffer emit:^(xMetalCommandBuffer *cmd,NSSet *resident,Metal4Replay &) {
        [cmd beginNativeEncoding];
        if (barrier) [cmd recordQueueBarrier];
        auto work=[xMetalAccelerationWork new];
        work->device=cmd.device;
        work->op=op;
        work->source=(id)source;
        work->target=(id)target;
        work->descriptor=snapshot;
        work->range=range;
        work->update=options;
        work->width=8;
        work->resident=resident;
        [cmd recordWork:work error:kIOReturnSuccess];
        [cmd endNativeEncoding];
    }];
    _barrier=NO;
}
- (void)buildAccelerationStructure:(id<MTLAccelerationStructure>)target descriptor:(MTL4AccelerationStructureDescriptor *)desc
                     scratchBuffer:(MTL4BufferRange)scratch
{
    [self acceleration:AccelOp::Build source:nil target:target descriptor:desc range:scratch update:updateAll];
}
- (void)refitAccelerationStructure:(id<MTLAccelerationStructure>)source descriptor:(MTL4AccelerationStructureDescriptor *)desc
                       destination:(id<MTLAccelerationStructure>)target scratchBuffer:(MTL4BufferRange)scratch
{
    [self acceleration:AccelOp::Refit source:source target:target?:source descriptor:desc range:scratch update:updateAll];
}
- (void)refitAccelerationStructure:(id<MTLAccelerationStructure>)source descriptor:(MTL4AccelerationStructureDescriptor *)desc
                       destination:(id<MTLAccelerationStructure>)target scratchBuffer:(MTL4BufferRange)scratch
                           options:(MTLAccelerationStructureRefitOptions)options
{
    [self acceleration:AccelOp::Refit source:source target:target?:source descriptor:desc range:scratch update:options];
}
- (void)copyAccelerationStructure:(id<MTLAccelerationStructure>)source toAccelerationStructure:(id<MTLAccelerationStructure>)target
{
    [self acceleration:AccelOp::Copy source:source target:target descriptor:nil range:MTL4BufferRange{} update:0];
}
- (void)copyAndCompactAccelerationStructure:(id<MTLAccelerationStructure>)source toAccelerationStructure:(id<MTLAccelerationStructure>)target
{
    [self acceleration:AccelOp::Compact source:source target:target descriptor:nil range:MTL4BufferRange{} update:0];
}
- (void)writeCompactedAccelerationStructureSize:(id<MTLAccelerationStructure>)source toBuffer:(MTL4BufferRange)buffer
{
    [self acceleration:AccelOp::Size source:source target:nil descriptor:nil range:buffer update:0];
}
