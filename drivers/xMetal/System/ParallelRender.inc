// SPDX-License-Identifier: BSD-2-Clause-Patent
@implementation xMetalParallelRenderCommandEncoder {
    xMetalRenderCommandEncoder *_root;
    NSMutableArray<xMetalRenderCommandEncoder *> *_children;
}
@synthesize label=_label;
- (instancetype)initWithRoot:(xMetalRenderCommandEncoder *)root
{
    if ((self=[super init])) {
        _root=root;
        _children=[NSMutableArray array];
    }
    return self;
}
- (id<MTLDevice>)device { return (id)_root.device; }
- (id<MTLRenderCommandEncoder>)renderCommandEncoder
{
    @synchronized (self) {
        auto child=[_root newParallelChild];
        if (child) [_children addObject:child];
        return (id)child;
    }
}
- (void)endEncoding
{
    @synchronized (self) {
        [_root finishChildren:_children];
        _children=nil;
    }
}
- (void)insertDebugSignpost:(NSString *)s { [_root insertDebugSignpost:s]; }
- (void)pushDebugGroup:(NSString *)s { [_root pushDebugGroup:s]; }
- (void)popDebugGroup { [_root popDebugGroup]; }
- (void)barrierAfterQueueStages:(MTLStages)after beforeStages:(MTLStages)before
{
    [_root barrierAfterQueueStages:after beforeStages:before];
}
- (void)setColorStoreAction:(MTLStoreAction)a atIndex:(NSUInteger)i { [_root setColorStoreAction:a atIndex:i]; }
- (void)setDepthStoreAction:(MTLStoreAction)a { [_root setDepthStoreAction:a]; }
- (void)setStencilStoreAction:(MTLStoreAction)a { [_root setStencilStoreAction:a]; }
- (void)setColorStoreActionOptions:(MTLStoreActionOptions)o atIndex:(NSUInteger)i
{
    [_root setColorStoreActionOptions:o atIndex:i];
}
- (void)setDepthStoreActionOptions:(MTLStoreActionOptions)o { [_root setDepthStoreActionOptions:o]; }
- (void)setStencilStoreActionOptions:(MTLStoreActionOptions)o { [_root setStencilStoreActionOptions:o]; }
@end
