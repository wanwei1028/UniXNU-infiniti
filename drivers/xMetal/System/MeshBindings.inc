// SPDX-License-Identifier: BSD-2-Clause-Patent
- (void)setObjectThreadgroupMemoryLength:(NSUInteger)length atIndex:(NSUInteger)i
{
    [self checkActive];
    auto *s=stage(_object,_owner);
    if (!s) return;
    if (i>=31 || length%16 || length>_device.maxThreadgroupMemoryLength-(s->total-s->memory[i])) {
        [_owner recordEncoderError:kIOReturnBadArgument];
        return;
    }
    s->total=s->total-s->memory[i]+length;
    s->memory[i]=length;
}

- (void)bindSampledTexture:(xMetalTexture *)texture slot:(NSUInteger)i stage:(StageSamples *)s
{
    if (!s) return;
    // Direct VS textures have the same sampled-only format and ownership
    // contract as FS textures. Object/mesh bindings still use storage views.
    // Check the exact reflected shape and destination aliases at draw time.
    if (s==_vertexSamples.get()) {
        if (i>=32 || (texture && (!fragmentInput(_device,texture) ||
            (texture.textureType!=MTLTextureType2D && !cubeTextureType(texture.textureType)))))
            [_owner recordEncoderError:kIOReturnBadArgument];
        else s->textures[i]=texture;
        return;
    }
    if (i>=32 || (texture && (object_getClass(texture)!=xMetalTexture.class || texture.device!=_device ||
        !(shaderUsage(texture.usage)&1) || texture.textureType!=MTLTextureType2D || texture.sampleCount!=1 ||
        texture.storageMode==MTLStorageModeMemoryless || storageFormat(texture.pixelFormat)==air::TextureFormat::Invalid)))
        [_owner recordEncoderError:kIOReturnBadArgument];
    else s->textures[i]=texture;
}
- (void)bindSampler:(xMetalSamplerState *)sampler slot:(NSUInteger)i stage:(StageSamples *)s clamp:(SamplerClamp)lod
{
    if (!s) return;
    if (i>=16 || (sampler && (object_getClass(sampler)!=xMetalSamplerState.class || sampler.device!=_device))) {
        [_owner recordEncoderError:kIOReturnBadArgument];
        return;
    }
    s->samplers[i]=sampler;
    s->clamps[i]=sampler ? lod : SamplerClamp{};
}

#define XMETAL_MESH_INPUTS(Name,Slot) \
- (void)set##Name##Buffer:(xMetalBuffer *)b offset:(NSUInteger)o atIndex:(NSUInteger)i \
{ \
    [self checkActive]; \
    auto *s=stage(Slot,_owner); \
    if (s && !s->inputs.bind(_device,b,o,i)) [_owner recordEncoderError:kIOReturnBadArgument]; \
} \
- (void)set##Name##BufferOffset:(NSUInteger)o atIndex:(NSUInteger)i \
{ \
    [self checkActive]; \
    if (i>=31 || !Slot || !Slot->inputs.buffers[i] || !Slot->inputs.bind(_device,Slot->inputs.buffers[i],o,i)) \
        [_owner recordEncoderError:kIOReturnBadArgument]; \
} \
- (void)set##Name##Buffers:(const id<MTLBuffer> __unsafe_unretained *)buffers \
                   offsets:(const NSUInteger *)offsets withRange:(NSRange)r \
{ \
    if (![self validRange:r capacity:31 data:offsets ? buffers : nullptr]) return; \
    for (NSUInteger i=0;i<r.length;++i) \
        [self set##Name##Buffer:(xMetalBuffer *)buffers[i] offset:offsets[i] atIndex:r.location+i]; \
} \
- (void)set##Name##Bytes:(const void *)bytes length:(NSUInteger)n atIndex:(NSUInteger)i \
{ \
    [self checkActive]; \
    auto *s=stage(Slot,_owner); \
    if (s) { \
        auto status=s->inputs.capture(_device.session,bytes,n,i); \
        if (status) [_owner recordEncoderError:status]; \
    } \
}

#define XMETAL_STAGE_SAMPLES(Name,Slot) \
- (void)set##Name##Texture:(xMetalTexture *)t atIndex:(NSUInteger)i \
{ \
    [self checkActive]; \
    [self bindSampledTexture:t slot:i stage:stage(Slot,_owner)]; \
} \
- (void)set##Name##Textures:(const id<MTLTexture> __unsafe_unretained *)textures withRange:(NSRange)r \
{ \
    if (![self validRange:r capacity:32 data:textures]) return; \
    for (NSUInteger i=0;i<r.length;++i) \
        [self set##Name##Texture:(xMetalTexture *)textures[i] atIndex:r.location+i]; \
} \
- (void)set##Name##SamplerState:(xMetalSamplerState *)sampler atIndex:(NSUInteger)i \
{ \
    [self checkActive]; \
    [self bindSampler:sampler slot:i stage:stage(Slot,_owner) clamp:SamplerClamp{}]; \
} \
- (void)set##Name##SamplerState:(xMetalSamplerState *)sampler lodMinClamp:(float)low \
                   lodMaxClamp:(float)high atIndex:(NSUInteger)i \
{ \
    [self checkActive]; \
    if (!sm8850gpu::draw::detail::validLod(low,high)) [_owner recordEncoderError:kIOReturnBadArgument]; \
    else [self bindSampler:sampler slot:i stage:stage(Slot,_owner) clamp:SamplerClamp{low,high}]; \
} \
- (void)set##Name##SamplerStates:(const id<MTLSamplerState> __unsafe_unretained *)states withRange:(NSRange)r \
{ \
    if (![self validRange:r capacity:16 data:states]) return; \
    for (NSUInteger i=0;i<r.length;++i) \
        [self set##Name##SamplerState:(xMetalSamplerState *)states[i] atIndex:r.location+i]; \
} \
- (void)set##Name##SamplerStates:(const id<MTLSamplerState> __unsafe_unretained *)states \
                    lodMinClamps:(const float *)low lodMaxClamps:(const float *)high withRange:(NSRange)r \
{ \
    if (![self validRange:r capacity:16 data:low && high ? states : nullptr]) return; \
    for (NSUInteger i=0;i<r.length;++i) \
        [self set##Name##SamplerState:(xMetalSamplerState *)states[i] lodMinClamp:low[i] \
                           lodMaxClamp:high[i] atIndex:r.location+i]; \
}

XMETAL_MESH_INPUTS(Object,_object)
XMETAL_MESH_INPUTS(Mesh,_mesh)
XMETAL_STAGE_SAMPLES(Object,_object)
XMETAL_STAGE_SAMPLES(Mesh,_mesh)
XMETAL_STAGE_SAMPLES(Vertex,_vertexSamples)
#undef XMETAL_STAGE_SAMPLES
#undef XMETAL_MESH_INPUTS
