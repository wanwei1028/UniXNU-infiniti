// SPDX-License-Identifier: BSD-2-Clause-Patent
- (instancetype)initWithMesh:(MTLMeshRenderPipelineDescriptor *)d device:(xMetalDevice *)device error:(NSError **)error
{
    if (!(self=[super init])) return nil;
    auto o=(xMetalFunction *)d.objectFunction,m=(xMetalFunction *)d.meshFunction,f=(xMetalFunction *)d.fragmentFunction;
    auto valid=[&](xMetalFunction *fn,MTLFunctionType type) {
        return object_getClass(fn)==xMetalFunction.class && fn.device==device && fn.functionType==type &&
               !fn.functionConstantsDictionary.count;
    };
    auto required=[](MTLSize a,NSUInteger width) {
        return (!a.width && !a.height && !a.depth) || (a.width==width && a.height==1 && a.depth==1);
    };
    const auto c=d.colorAttachments[0];
    const auto validation=d.shaderValidation;
    auto supported=valid(o,MTLFunctionTypeObject) && valid(m,MTLFunctionTypeMesh) &&
        valid(f,MTLFunctionTypeFragment) && o.library==m.library && !f.variant &&
        (!d.maxTotalThreadsPerObjectThreadgroup || d.maxTotalThreadsPerObjectThreadgroup==1) &&
        (!d.payloadMemoryLength || d.payloadMemoryLength==16) &&
        !d.meshThreadgroupSizeIsMultipleOfThreadExecutionWidth && !d.objectThreadgroupSizeIsMultipleOfThreadExecutionWidth &&
        required(d.requiredThreadsPerObjectThreadgroup,1) &&
        d.rasterSampleCount==1 && d.rasterizationEnabled && !d.alphaToCoverageEnabled && !d.alphaToOneEnabled &&
        d.maxVertexAmplificationCount==1 && !d.depthAttachmentPixelFormat && !d.stencilAttachmentPixelFormat &&
        xMetalValidArchives(device,d.binaryArchives) && emptyLinks(d.objectLinkedFunctions) &&
        emptyLinks(d.meshLinkedFunctions) && emptyLinks(d.fragmentLinkedFunctions) &&
        (validation==MTLShaderValidationDefault || validation==MTLShaderValidationDisabled) &&
        !c.blendingEnabled && c.writeMask==MTLColorWriteMaskAll &&
        (c.pixelFormat==MTLPixelFormatRGBA8Unorm || c.pixelFormat==MTLPixelFormatBGRA8Unorm);
    for (unsigned i=1;i<8;++i) supported&=d.colorAttachments[i].pixelFormat==MTLPixelFormatInvalid;
    if (!supported) {
        reject(error,MTLLibraryErrorUnsupported,@"Unsupported mesh functions, grid or render targets");
        return nil;
    }
    try {
        std::string reason;
        const air::ConstantAssignments none;
        auto compiled=air::MeshCompiler::compile(device.chipID,*m.library.catalog,o.entryName.UTF8String,
            o.variant ? o.variant->bindings : none,m.entryName.UTF8String,m.variant ? m.variant->bindings : none,reason);
        if (!compiled) {
            reject(error,MTLLibraryErrorUnsupported,[NSString stringWithUTF8String:reason.c_str()]);
            return nil;
        }
        _meshGroups=compiled->groups;
        _meshVertices=compiled->vertices;
        if ((d.maxTotalThreadsPerMeshThreadgroup && d.maxTotalThreadsPerMeshThreadgroup!=_meshVertices) ||
            (d.maxTotalThreadgroupsPerMeshGrid && d.maxTotalThreadgroupsPerMeshGrid<_meshGroups) ||
            !required(d.requiredThreadsPerMeshThreadgroup,_meshVertices)) {
            reject(error,MTLLibraryErrorUnsupported,@"Incompatible mesh group dimensions");
            return nil;
        }
        auto cs=std::make_shared<ProgramSet>(),vs=std::make_shared<ProgramSet>(),fs=std::make_shared<ProgramSet>();
        vs->primary=std::move(compiled->vertex);
        cs->primary=std::move(compiled->compute);
        fs->primary=f.library.catalog->compile(device.chipID,f.entryName.UTF8String,air::Stage::Fragment,0,reason);
        if (!fs->primary || !NativeDraw::supports(*vs->primary,*fs->primary) ||
            sm8850gpu::compute::elementWidth(*cs->primary)!=16) {
            reject(error,MTLLibraryErrorUnsupported,@"Mesh exports and fragment inputs do not link");
            return nil;
        }
        _meshPayload=[device newBufferWithLength:air::MeshProgram::bufferBytes*std::max(4u,_meshGroups)
                                         options:MTLResourceStorageModeShared];
        if (!_meshPayload.contents || cs->prepare(device.session) || vs->prepare(device.session) ||
            fs->prepare(device.session)) {
            reject(error,MTLLibraryErrorInternal,@"Mesh pipeline resource allocation failed");
            return nil;
        }
        std::memcpy(_meshPayload.contents,compiled->payload.data(),sizeof(compiled->payload));
        _mesh=cs;
        _supportsIndirectCommands=d.supportIndirectCommandBuffers;
        _vs=vs;
        _fs=fs;
        _device=device;
        _label=[d.label copy];
        _formats[0]=_colorPixelFormat=c.pixelFormat;
        _rasterSampleCount=1;
        return self;
    } catch (const std::bad_alloc &) {
        reject(error,MTLLibraryErrorInternal,@"Mesh pipeline allocation failed");
        return nil;
    }
}
- (const air::Shader *)meshExport { return _mesh ? _mesh->primary.get() : nullptr; }
- (BOOL)supportIndirectCommandBuffers { return _supportsIndirectCommands; }
- (uint32_t)meshChildGroups { return _meshGroups; }
- (uint32_t)meshVertices { return _meshVertices; }
- (xMetalBuffer *)payloadForGroups:(NSUInteger)count
{
    const auto bytes=count*air::MeshProgram::bufferBytes;
    if (bytes<=_meshPayload.length) return _meshPayload;
    auto payload=[_device newBufferWithLength:bytes options:MTLResourceStorageModeShared];
    if (!payload.contents) return nil;
    std::memcpy(payload.contents,_meshPayload.contents,16);
    return payload;
}
- (NSUInteger)maxTotalThreadsPerObjectThreadgroup { return _mesh ? 1 : 0; }
- (NSUInteger)maxTotalThreadsPerMeshThreadgroup { return _meshVertices; }
- (NSUInteger)objectThreadExecutionWidth { return _mesh ? 1 : 0; }
- (NSUInteger)meshThreadExecutionWidth { return _mesh ? _mesh->primary->binary().subgroup_size : 0; }
- (NSUInteger)maxTotalThreadgroupsPerMeshGrid { return _meshGroups; }
- (MTLSize)requiredThreadsPerObjectThreadgroup { return _mesh ? MTLSizeMake(1,1,1) : MTLSize{}; }
- (MTLSize)requiredThreadsPerMeshThreadgroup { return _mesh ? MTLSizeMake(_meshVertices,1,1) : MTLSize{}; }
