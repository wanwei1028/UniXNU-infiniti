// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetal4.h"
#import "../xMetalLibrary.h"
#import "../xMetalRender.h"
#import "../xMetalTile.h"
#import "../xMetalSampler.h"
#import "../xMetalResourceID.h"

@interface xMetalComputeCommandEncoder (IndirectThreads)
- (void)dispatchIndirectThreads:(xMetalBuffer *)buffer offset:(NSUInteger)offset;
@end
@interface xMetalComputePipelineState (IndirectInputs)
- (BOOL)usesIndirectSource;
- (BOOL)isGeneralCompute;
- (BOOL)isIndirectCompute;
- (void)setSupportIndirectCommandBuffers:(BOOL)enabled;
@end
@interface xMetalRenderCommandEncoder (Metal4Indirect)
- (void)drawIndirect:(MTLPrimitiveType)type indexType:(MTLIndexType)format buffer:(xMetalBuffer *)indices
               start:(NSUInteger)start length:(NSUInteger)bytes arguments:(xMetalBuffer *)buffer offset:(NSUInteger)offset;
- (void)drawIndirectMesh4:(xMetalBuffer *)buffer offset:(NSUInteger)offset object:(MTLSize)o mesh:(MTLSize)m;
@end

namespace sparse4 {
xMetalTexture *shaderView(xMetalCommandBuffer *,NSSet *,id);
}
namespace {
void require4(bool ok,NSString *reason)
{
    if (!ok) [NSException raise:NSInvalidArgumentException format:@"%@",reason];
}

id error4(NSError **out,NSString *reason,NSInteger code=MTL4CommandQueueErrorNotPermitted)
{
    if (out) *out=[NSError errorWithDomain:MTL4CommandQueueErrorDomain code:code
                                  userInfo:@{NSLocalizedDescriptionKey:reason}];
    return nil;
}

xMetalBuffer *residentBuffer(NSSet *resources,MTLGPUAddress address,NSUInteger &offset,
                             NSUInteger bytes,NSUInteger alignment)
{
    // Every set is checked against the command device before expansion.
    auto device=(xMetalDevice *)[(id<MTLResource>)resources.anyObject device];
    return xMetalResolveArgumentAddress(device,address,bytes,alignment,resources,nil,true,false,&offset);
}

xMetalBuffer *residentBuffer(NSSet *resources,MTLGPUAddress address,NSUInteger &offset)
{
    return residentBuffer(resources,address,offset,1,1);
}

bool residentTexture(NSSet *resources,xMetalTexture *texture)
{
    if (!texture.backing || texture.isAliasable) return false;
    for (auto view=texture;view;view=view.parentTexture)
        if ([resources containsObject:view] || (view.buffer && [resources containsObject:view.buffer]) ||
            (view.heap && [resources containsObject:view.heap])) return true;
    return false;
}

struct Metal4Bindings {
    MTLGPUAddress addresses[31]{};
    NSUInteger strides[31]{};
    MTLResourceID resources[31]{},textures[128]{},samplers[16]{};

    void clearBufferSlots()
    {
        // An explicit ICB supplies the buffer slots. Textures and samplers
        // still come from the argument table at executeCommandsInBuffer.
        std::fill_n(addresses,31,0);
        std::fill_n(strides,31,0);
        std::fill_n(resources,31,MTLResourceID{});
    }

    static bool bindTable(xMetalDevice *device,id value,NSUInteger i,xMetalComputeCommandEncoder *compute,
                          xMetalRenderCommandEncoder *render,bool vertex,xMetalTileCommandEncoder *tile)
    {
        auto c=(id<MTLComputeCommandEncoder>)compute;
        auto r=(id<MTLRenderCommandEncoder>)(tile ? (id)tile : (id)render);
        const auto stage=compute ? MTLRenderStages(0) : tile ? MTLRenderStageTile :
                         vertex ? MTLRenderStageVertex : MTLRenderStageFragment;
        if (xMetalAcceptBinding(device,value,MTLDataTypePrimitiveAccelerationStructure,stage)) {
            if (c) [c setAccelerationStructure:value atBufferIndex:i];
            else if (tile) [r setTileAccelerationStructure:value atBufferIndex:i];
            else if (vertex) [r setVertexAccelerationStructure:value atBufferIndex:i];
            else [r setFragmentAccelerationStructure:value atBufferIndex:i];
        } else if (xMetalAcceptBinding(device,value,MTLDataTypeVisibleFunctionTable,stage)) {
            if (c) [c setVisibleFunctionTable:value atBufferIndex:i];
            else if (tile) [r setTileVisibleFunctionTable:value atBufferIndex:i];
            else if (vertex) [r setVertexVisibleFunctionTable:value atBufferIndex:i];
            else [r setFragmentVisibleFunctionTable:value atBufferIndex:i];
        } else if (xMetalAcceptBinding(device,value,MTLDataTypeIntersectionFunctionTable,stage)) {
            if (c) [c setIntersectionFunctionTable:value atBufferIndex:i];
            else if (tile) [r setTileIntersectionFunctionTable:value atBufferIndex:i];
            else if (vertex) [r setVertexIntersectionFunctionTable:value atBufferIndex:i];
            else [r setFragmentIntersectionFunctionTable:value atBufferIndex:i];
        } else return false;
        return true;
    }

    bool apply(xMetalComputeCommandEncoder *encoder,xMetalCommandBuffer *cmd,NSSet *resident,
               xMetalRenderCommandEncoder *render=nil,MTLRenderStages stage=MTLRenderStages(0),
               const Metal4Bindings *prior=nullptr) const
    {
        auto device=cmd.device;
        const auto r=(id<MTLRenderCommandEncoder>)render;
        const bool vertex=stage==MTLRenderStageVertex,object=stage==MTLRenderStageObject,mesh=stage==MTLRenderStageMesh;
        auto tile=stage==MTLRenderStageTile ? (xMetalTileCommandEncoder *)(id)render : nil;
        for (NSUInteger i=0;i<31;++i) {
            xMetalBuffer *buffer=nil;
            NSUInteger offset=0;
            if (resources[i]._impl) {
                id item=xMetalResolveResourceID(device,resources[i]);
                bool table=xMetalTableResource(item);
                if (!table && object_getClass(item)!=xMetalBuffer.class) return false;
                if (![resident containsObject:item]) {
                    auto heap=[(id<MTLResource>)item heap];
                    if (!heap || ![resident containsObject:heap]) return false;
                }
                if (table) {
                    if (object || mesh || !bindTable(device,item,i,encoder,render,vertex,tile)) return false;
                    continue;
                }
                buffer=item;
                if (!buffer.backing || buffer.isAliasable) return false;
            } else if (addresses[i]) {
                buffer=residentBuffer(resident,addresses[i],offset);
                if (!buffer || buffer.device!=device) return false;
            } else if (!prior || (!prior->addresses[i] && !prior->resources[i]._impl)) continue;
            if (encoder) [encoder setBuffer:buffer offset:offset atIndex:i];
            else if (tile) [tile setTileBuffer:buffer offset:offset atIndex:i];
            else if (object) [r setObjectBuffer:(id)buffer offset:offset atIndex:i];
            else if (mesh) [r setMeshBuffer:(id)buffer offset:offset atIndex:i];
            else if (vertex && buffer) [render setVertexBuffer:buffer offset:offset attributeStride:strides[i] atIndex:i];
            else if (vertex) [render setVertexBuffer:nil offset:0 atIndex:i];
            else [render setFragmentBuffer:buffer offset:offset atIndex:i];
        }
        for (NSUInteger i=0;i<128;++i) {
            id item=nil;
            if (textures[i]._impl) {
                item=xMetalResolveResourceID(device,textures[i]);
                if (sparse4::resource(item)) {
                    item=sparse4::shaderView(cmd,resident,item);
                    if (!item) return false;
                } else if (object_getClass(item)!=xMetalTexture.class || !residentTexture(resident,item)) return false;
            } else if (!prior || !prior->textures[i]._impl) continue;
            if (encoder) [encoder setTexture:item atIndex:i];
            else if (tile) [tile setTileTexture:item atIndex:i];
            else if (object) [r setObjectTexture:item atIndex:i];
            else if (mesh) [r setMeshTexture:item atIndex:i];
            else if (vertex) [r setVertexTexture:item atIndex:i];
            else [render setFragmentTexture:item atIndex:i];
        }
        for (NSUInteger i=0;i<16;++i) {
            id item=nil;
            if (samplers[i]._impl) {
                item=xMetalResolveResourceID(device,samplers[i]);
                if (object_getClass(item)!=xMetalSamplerState.class) return false;
            } else if (!prior || !prior->samplers[i]._impl) continue;
            if (encoder) [encoder setSamplerState:item atIndex:i];
            else if (tile) [tile setTileSamplerState:item atIndex:i];
            else if (object) [r setObjectSamplerState:item atIndex:i];
            else if (mesh) [r setMeshSamplerState:item atIndex:i];
            else if (vertex) [r setVertexSamplerState:item atIndex:i];
            else [render setFragmentSamplerState:item atIndex:i];
        }
        return true;
    }
};
}

@interface xMetal4ArgumentTable : NSObject <MTL4ArgumentTable>
@property (nonatomic,readonly) id<MTLDevice> device;
@property (nonatomic,readonly) NSString *label;
- (Metal4Bindings)snapshot;
@end

@implementation xMetal4ArgumentTable {
    Metal4Bindings _data;
    NSUInteger _buffers,_textures,_samplers;
    BOOL _dynamic;
}
- (instancetype)initWithDevice:(xMetalDevice *)device descriptor:(MTL4ArgumentTableDescriptor *)d
{
    if ((self=[super init])) {
        _device=(id)device;
        _label=[d.label copy];
        _buffers=d.maxBufferBindCount;
        _textures=d.maxTextureBindCount;
        _samplers=d.maxSamplerStateBindCount;
        if (_buffers>31 || _textures>128 || _samplers>16) return nil;
        _dynamic=d.supportAttributeStrides;
        std::fill_n(_data.strides,31,MTLAttributeStrideStatic);
    }
    return self;
}
- (void)setAddress:(MTLGPUAddress)address atIndex:(NSUInteger)i
{
    require4(i<_buffers,@"Invalid Metal 4 buffer slot");
    @synchronized (self) {
        _data.addresses[i]=address;
        _data.strides[i]=MTLAttributeStrideStatic;
        _data.resources[i]={};
    }
}
- (void)setAddress:(MTLGPUAddress)address attributeStride:(NSUInteger)stride atIndex:(NSUInteger)i
{
    require4(_dynamic && i<_buffers && (stride==MTLAttributeStrideStatic || (stride && stride<4096)),
             @"Invalid Metal 4 attribute slot or stride");
    @synchronized (self) {
        _data.addresses[i]=address;
        _data.strides[i]=stride;
        _data.resources[i]={};
    }
}
- (void)setResource:(MTLResourceID)resource atBufferIndex:(NSUInteger)i
{
    require4(i<_buffers,@"Invalid Metal 4 resource slot");
    @synchronized (self) {
        _data.resources[i]=resource;
        _data.addresses[i]=0;
        _data.strides[i]=MTLAttributeStrideStatic;
    }
}
- (void)setTexture:(MTLResourceID)texture atIndex:(NSUInteger)i
{
    require4(i<_textures,@"Invalid Metal 4 texture slot");
    @synchronized (self) { _data.textures[i]=texture; }
}
- (void)setSamplerState:(MTLResourceID)sampler atIndex:(NSUInteger)i
{
    require4(i<_samplers,@"Invalid Metal 4 sampler slot");
    @synchronized (self) { _data.samplers[i]=sampler; }
}
- (Metal4Bindings)snapshot { @synchronized (self) { return _data; } }
@end

// A suspended pass lives only for the duration of one queue commit. Never
// attach it to the recording or allocator, which may be replayed concurrently.
namespace {
struct Metal4Replay {
    MTLRenderPassDescriptor *pass=nil;
    xMetalRenderCommandEncoder *encoder=nil;
    BOOL barrier=NO;
};
}
typedef void (^Metal4Command)(xMetalCommandBuffer *,NSSet *,Metal4Replay &);

@interface xMetal4CommandAllocator : NSObject <MTL4CommandAllocator>
@property (nonatomic,readonly) id<MTLDevice> device;
@property (nonatomic,readonly) NSString *label;
@end

@implementation xMetal4CommandAllocator {
    std::vector<Metal4Command> _commands;
    NSUInteger _generation,_pending;
    BOOL _busy;
}
- (instancetype)initWithDevice:(xMetalDevice *)device label:(NSString *)label
{
    if ((self=[super init])) {
        _device=(id)device;
        _label=[label copy];
        try { _commands.reserve(128); } catch (const std::bad_alloc &) { return nil; }
    }
    return self;
}
- (uint64_t)allocatedSize { @synchronized (self) { return _commands.capacity()*sizeof(Metal4Command); } }
- (NSUInteger)begin:(NSUInteger *)generation
{
    @synchronized (self) {
        require4(!_busy,@"Metal 4 command allocator is already recording");
        _busy=YES;
        *generation=_generation;
        return _commands.size();
    }
}
- (void)append:(Metal4Command)command
{
    @synchronized (self) {
        require4(_busy,@"Metal 4 allocator is idle");
        try { _commands.push_back([command copy]); }
        catch (const std::bad_alloc &) { [NSException raise:NSMallocException format:@"Metal 4 command allocation"]; }
    }
}
- (NSUInteger)finish
{
    @synchronized (self) {
        _busy=NO;
        return _commands.size();
    }
}
- (NSArray *)acquire:(NSRange)range generation:(NSUInteger)generation
{
    @synchronized (self) {
        require4(_generation==generation && NSMaxRange(range)<=_commands.size(),@"Metal 4 command memory reset");
        auto ops=[NSMutableArray arrayWithCapacity:range.length];
        for (NSUInteger i=range.location;i<NSMaxRange(range);++i) [ops addObject:_commands[i]];
        ++_pending;
        return ops;
    }
}
- (void)retire { @synchronized (self) { --_pending; } }
- (void)reset
{
    @synchronized (self) {
        require4(!_busy && !_pending,@"Metal 4 allocator is in use");
        _commands.clear();
        ++_generation;
    }
}
@end

#include "Metal4Recording.inc"
#include "Metal4Render.inc"
#include "Metal4Queue.inc"
#include "Metal4Compiler.inc"
#include "MetalAPICompleteness.inc"
