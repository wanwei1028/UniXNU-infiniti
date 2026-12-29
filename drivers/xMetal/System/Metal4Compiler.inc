// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalTile.h"
#import "BindingReflection.h"

@interface xMetalRenderPipelineState (Metal4AttachmentMap)
- (void)configureMetal4Mapping:(BOOL)inherited;
- (void)configureMetal4Indirect:(BOOL)enabled;
@end

@interface xMetalDynamicLibrary : NSObject <MTLDynamicLibrary>
@property(nonatomic,readonly) id<MTLDevice> device;
@property(nonatomic,readonly) NSString *installName;
@property(atomic,copy) NSString *label;
@property(nonatomic,readonly) NSArray<xMetalFunction *> *definitions;
- (instancetype)initWithDevice:(xMetalDevice *)device library:(xMetalLibrary *)library
                            installName:(NSString *)installName;
@end

namespace {
char preloadKey4, vertexPreloadKey4, vertexBinaryKey4;
thread_local void *activeCompilerTask4;
using CompileWork4=id (^)(NSError **);

id compileError4(NSError **out,NSString *reason,NSInteger code=MTLLibraryErrorUnsupported)
{
    if (out) *out=[NSError errorWithDomain:MTLLibraryErrorDomain code:code
                                  userInfo:@{NSLocalizedDescriptionKey:reason}];
    return nil;
}

bool staticOptions4(MTL4StaticLinkingDescriptor *d)
{
    return !d || ([d isKindOfClass:MTL4StaticLinkingDescriptor.class] &&
        (!d.functionDescriptors || [d.functionDescriptors isKindOfClass:NSArray.class]) &&
        (!d.privateFunctionDescriptors || [d.privateFunctionDescriptors isKindOfClass:NSArray.class]) &&
        (!d.groups || [d.groups isKindOfClass:NSDictionary.class]));
}
bool linked4(MTL4StaticLinkingDescriptor *d)
{
    return !staticOptions4(d) || d.functionDescriptors.count || d.privateFunctionDescriptors.count || d.groups.count;
}

bool supported4(MTL4PipelineDescriptor *d,id link=nil)
{
    auto v=d.options.shaderValidation;
    return d && !link && xMetalReflectable(MTLPipelineOption(d.options.shaderReflection)) &&
        (v==MTLShaderValidationDefault || v==MTLShaderValidationDisabled);
}

bool stageOptions4(MTL4PipelineStageDynamicLinkingDescriptor *d)
{
    return [d isKindOfClass:MTL4PipelineStageDynamicLinkingDescriptor.class] &&
        d.maxCallStackDepth==1 && (!d.preloadedLibraries ||
            [d.preloadedLibraries isKindOfClass:NSArray.class]) &&
        (!d.binaryLinkedFunctions || [d.binaryLinkedFunctions isKindOfClass:NSArray.class]);
}

bool stageInputs4(MTL4PipelineStageDynamicLinkingDescriptor *d)
{
    return d.binaryLinkedFunctions.count || d.preloadedLibraries.count;
}
bool renderLink4(MTL4RenderPipelineDynamicLinkingDescriptor *d)
{
    if (![d isKindOfClass:MTL4RenderPipelineDynamicLinkingDescriptor.class] ||
        !stageOptions4(d.vertexLinkingDescriptor) || !stageOptions4(d.fragmentLinkingDescriptor) ||
        (!stageInputs4(d.vertexLinkingDescriptor) && !stageInputs4(d.fragmentLinkingDescriptor))) return false;
    for (auto stage:{d.tileLinkingDescriptor,d.objectLinkingDescriptor,d.meshLinkingDescriptor})
        if (!stageOptions4(stage) || stage.binaryLinkedFunctions.count || stage.preloadedLibraries.count) return false;
    return true;
}

// A captured binary carries the validated AIR for one visible definition.
// Relink that exact definition when creating a PSO. The A840 compiler
// resolves the call before emitting IR3, so no runtime call stack is needed.
MTLLinkedFunctions *binaryFunctions4(xMetalDevice *device,MTL4PipelineStageDynamicLinkingDescriptor *stage,
                                      NSSet *imports,NSError **error)
{
    if (!stageOptions4(stage) || (!stage.binaryLinkedFunctions.count && !stage.preloadedLibraries.count) ||
        stage.binaryLinkedFunctions.count>16 || stage.preloadedLibraries.count>16)
        return compileError4(error,@"Expected visible binary functions and default linking options");
    auto names=[NSMutableSet set];
    auto functions=[NSMutableArray array];
    for (xMetal4BinaryFunction *binary in stage.binaryLinkedFunctions) {
        if (object_getClass(binary)!=xMetal4BinaryFunction.class || binary.definition.device!=device ||
            binary.functionType!=MTLFunctionTypeVisible || ![binary.name isEqual:binary.definition.name] ||
            !linkedBinary4(binary,binary.definition) || [names containsObject:binary.name])
            return compileError4(error,@"Expected a unique verified visible binary function on this device");
        [names addObject:binary.name];
        [functions addObject:binary.definition];
    }
    NSMutableSet *missing=[imports mutableCopy];
    auto installs=[NSMutableSet set];
    for (xMetalDynamicLibrary *lib in stage.preloadedLibraries) {
        if (object_getClass(lib)!=xMetalDynamicLibrary.class || lib.device!=(id)device ||
            !lib.definitions.count ||
            [installs containsObject:lib.installName])
            return compileError4(error,@"Invalid, foreign or duplicate dynamic library");
        [installs addObject:lib.installName];
        for (xMetalFunction *f in lib.definitions) {
            if (![imports containsObject:f.name]) continue;
            if (functions.count>=16 || [names containsObject:f.name])
                return compileError4(error,@"Duplicate preloaded function");
            [missing removeObject:f.name];
            [names addObject:f.name];
            [functions addObject:f];
        }
    }
    if (missing.count || (stage.preloadedLibraries.count && !imports.count))
        return compileError4(error,@"Unresolved or unused dynamic library imports");
    auto result=[MTLLinkedFunctions new];
    result.functions=functions;
    return result;
}

xMetalFunction *resolve4(xMetalDevice *device,MTL4FunctionDescriptor *d,NSError **error)
{
    MTL4SpecializedFunctionDescriptor *spec=nil;
    if ([d isKindOfClass:MTL4SpecializedFunctionDescriptor.class]) {
        spec=(id)d;
        d=spec.functionDescriptor;
    }
    if (![d isKindOfClass:MTL4LibraryFunctionDescriptor.class])
        return compileError4(error,@"Expected a library function");
    auto entry=(MTL4LibraryFunctionDescriptor *)d;
    auto lib=(xMetalLibrary *)entry.library;
    if (object_getClass(lib)!=xMetalLibrary.class || lib.device!=device || !entry.name.length)
        return compileError4(error,@"Expected a named function on this device");
    if (spec) {
        auto fd=[MTLFunctionDescriptor functionDescriptor];
        fd.name=entry.name;
        fd.constantValues=spec.constantValues;
        fd.specializedName=spec.specializedName;
        return [lib newFunctionWithDescriptor:fd error:error];
    }
    auto f=[lib newFunctionWithName:entry.name];
    if (!f) compileError4(error,@"Library function not found",MTLLibraryErrorCompileFailure);
    return f;
}

MTLLinkedFunctions *staticFunctions4(xMetalDevice *device, MTL4StaticLinkingDescriptor *links,
                                    bool fragment, NSError **error)
{
    if (!staticOptions4(links)) return compileError4(error,@"Invalid static linking descriptor");
    auto resolveList=[&](NSArray *entries) -> NSArray<id<MTLFunction>> * {
        if (![entries isKindOfClass:NSArray.class])
            return compileError4(error,@"Expected a list of static functions");
        auto functions=[NSMutableArray arrayWithCapacity:entries.count];
        for (MTL4FunctionDescriptor *entry in entries) {
            auto def=resolve4(device,entry,error);
            if (!def) return nil;
            if (def.functionType!=MTLFunctionTypeVisible)
                return compileError4(error,@"Expected a visible static function");
            [functions addObject:def];
        }
        return functions;
    };
    auto result=[MTLLinkedFunctions new];
    if (links.functionDescriptors) {
        auto functions=resolveList(links.functionDescriptors);
        if (!functions) return nil;
        result.functions=functions;
    }
    if (links.privateFunctionDescriptors) {
        auto functions=resolveList(links.privateFunctionDescriptors);
        if (!functions) return nil;
        result.privateFunctions=functions;
    }
    if (links.groups.count) {
        if (!fragment || ![links.groups isKindOfClass:NSDictionary.class])
            return compileError4(error,@"Static function groups require a fragment pipeline");
        auto groups=[NSMutableDictionary dictionaryWithCapacity:links.groups.count];
        for (NSString *key in links.groups) {
            if (![key isKindOfClass:NSString.class] || !key.length)
                return compileError4(error,@"Invalid static function group name");
            auto functions=resolveList(links.groups[key]);
            if (!functions) return nil;
            groups[key]=functions;
        }
        result.groups=groups;
    }
    return result;
}

// A visible reference and a dynamic import have different AIR symbols.
// Resolve each via its own descriptor before passing the complete list to
// the typed linker. Private statics must not acquire a public handle.
MTLLinkedFunctions *stageFunctions4(xMetalDevice *device,MTL4PipelineStageDynamicLinkingDescriptor *stage,
                                    NSSet *imports,MTL4StaticLinkingDescriptor *named,bool fragment,NSError **error)
{
    auto dynamic=binaryFunctions4(device,stage,imports,error);
    if (!dynamic || !linked4(named)) return dynamic;
    if (!staticOptions4(named) || !stage.preloadedLibraries.count || named.groups.count ||
        named.functionDescriptors.count>16 || named.privateFunctionDescriptors.count>16)
        return compileError4(error,@"Unsupported mixed linking options");
    auto visible=staticFunctions4(device,named,fragment,error);
    if (!visible) return nil;
    auto names=[NSMutableSet set];
    for (NSArray *list in @[visible.functions ?: @[], visible.privateFunctions ?: @[], dynamic.functions]) {
        for (xMetalFunction *f in list) {
            if (names.count>=16 || !f.name.length || f.functionConstantsDictionary.count || [names containsObject:f.name])
                return compileError4(error,@"Expected up to sixteen distinct visible and preloaded definitions");
            [names addObject:f.name];
        }
    }
    visible.functions=[(visible.functions ?: @[]) arrayByAddingObjectsFromArray:dynamic.functions];
    return visible;
}
}

@interface xMetal4CompilerTask : NSObject <MTL4CompilerTask>
- (instancetype)initWithCompiler:(id<MTL4Compiler>)compiler work:(CompileWork4)work
                        callback:(void (^)(id,NSError *))callback;
@end

@implementation xMetal4CompilerTask {
    dispatch_group_t _group;
    id<MTL4Compiler> _compiler;
    MTL4CompilerTaskStatus _status;
}
- (instancetype)initWithCompiler:(id<MTL4Compiler>)compiler work:(CompileWork4)work
                        callback:(void (^)(id,NSError *))callback
{
    if ((self=[super init])) {
        _compiler=compiler;
        _status=MTL4CompilerTaskStatusScheduled;
        _group=dispatch_group_create();
        dispatch_group_enter(_group);
        xMetalCompileAsync(^dispatch_block_t {
            @synchronized (self) { self->_status=MTL4CompilerTaskStatusCompiling; }
            NSError *error=nil;
            id result=work(&error);
            if (!result && !error) compileError4(&error,@"Pipeline allocation failed",MTLLibraryErrorInternal);
            @synchronized (self) { self->_status=MTL4CompilerTaskStatusFinished; }
            return ^{
                auto prior=activeCompilerTask4;
                activeCompilerTask4=(__bridge void *)self;
                @try { callback(result,error); }
                @finally { activeCompilerTask4=prior; dispatch_group_leave(self->_group); }
            };
        });
    }
    return self;
}
- (id<MTL4Compiler>)compiler { return _compiler; }
- (MTL4CompilerTaskStatus)status { @synchronized (self) { return _status; } }
- (void)waitUntilCompleted
{
    if (activeCompilerTask4!=(__bridge void *)self) dispatch_group_wait(_group,DISPATCH_TIME_FOREVER);
}
@end

#include "PipelineSpecialization.inc"
#include "Metal4Archive.inc"

static NSSet *imports4(xMetalFunction *f)
{
    std::vector<std::string_view> names;
    auto catalog=f.library.catalog;
    if (!catalog || !catalog->dynamicImports(f.entryName.UTF8String,names)) return nil;
    auto result=[NSMutableSet set];
    for (auto name:names) {
        auto symbol=[[NSString alloc] initWithBytes:name.data() length:name.size() encoding:NSUTF8StringEncoding];
        if (!symbol) return nil;
        [result addObject:symbol];
    }
    return result;
}

@interface xMetal4Compiler : NSObject
@property(nonatomic,strong) xMetalDevice *device;
@property(nonatomic,copy) NSString *label;
@property(nonatomic,strong) xMetal4PipelineDataSetSerializer *pipelineDataSetSerializer;
@property(nonatomic,strong) xMetal4Archive *strictArchive;
@end

@interface xMetalLinkRecipe4 : NSObject
@property(nonatomic,strong) id<MTL4Compiler> compiler;
@property(nonatomic,copy) MTL4PipelineDescriptor *descriptor;
@property(nonatomic,copy) NSArray *definitions;
@end
@implementation xMetalLinkRecipe4
@end

namespace {
void rememberLinks4(id state,id compiler,MTL4PipelineDescriptor *d,NSArray *definitions)
{
    if (!state) return;
    auto recipe=[xMetalLinkRecipe4 new];
    recipe.compiler=compiler;
    recipe.descriptor=d;
    recipe.definitions=definitions ?: @[];
    objc_setAssociatedObject(state,&linkRecipe,recipe,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

id appendVisible(id pipeline,NSArray *functions,bool binary,NSError **error,NSArray *vertices)
{
    if (error) *error=nil;
    auto recipe=(xMetalLinkRecipe4 *)objc_getAssociatedObject(pipeline,&linkRecipe);
    if (!recipe || (functions && ![functions isKindOfClass:NSArray.class]) ||
        (vertices && ![vertices isKindOfClass:NSArray.class]) || (!functions.count && !vertices.count))
        return compileError4(error,@"Expected an extensible pipeline and visible definitions");
    const bool compute=[recipe.descriptor isKindOfClass:MTL4ComputePipelineDescriptor.class];
    auto render=compute ? nil : (MTL4RenderPipelineDescriptor *)recipe.descriptor;
    if ((vertices.count && !render.supportVertexBinaryLinking) ||
        (functions.count && !compute && !render.supportFragmentBinaryLinking))
        return compileError4(error,@"Binary linking disabled for the requested stage");
    // Ordinals are local to each stage. Append in order, preserving the other
    // stage unchanged, and publish neither list until both have been checked.
    auto combine=[&](NSArray *prior,NSArray *extra) -> NSArray * {
        NSArray *entries=[extra copy];
        if (entries.count>16 || prior.count>16-entries.count)
            return compileError4(error,@"Expected up to sixteen visible definitions per stage");
        auto combined=[NSMutableArray arrayWithArray:prior ?: @[]];
        for (id entry in entries) {
            if (binary) {
                if (object_getClass(entry)!=xMetal4BinaryFunction.class)
                    return compileError4(error,@"Expected a Metal 4 binary function");
                [combined addObject:entry];
            } else {
                auto f=(xMetalFunction *)entry;
                if (object_getClass(f)!=xMetalFunction.class || f.functionType!=MTLFunctionTypeVisible ||
                    f.device!=(id)recipe.compiler.device || f.functionConstantsDictionary.count)
                    return compileError4(error,@"Expected a concrete visible definition on this device");
                auto item=[[xMetal4BinaryFunction alloc] initWithFunction:f name:f.name input:archive4::linkInput(f)];
                if (!item) return compileError4(error,@"Could not encode visible definition");
                [combined addObject:item];
            }
        }
        return combined;
    };
    auto combined=combine(recipe.definitions,functions);
    if (!combined) return nil;
    // The compiler checks the complete set, including device, stage,
    // definition bytes and duplicate names. Never mutate the parent recipe.
    if (compute) {
        auto link=[MTL4PipelineStageDynamicLinkingDescriptor new];
        link.binaryLinkedFunctions=combined;
        link.preloadedLibraries=objc_getAssociatedObject(pipeline,&preloadKey4) ?: @[];
        return [recipe.compiler newComputePipelineStateWithDescriptor:(id)[recipe.descriptor copy]
             dynamicLinkingDescriptor:link compilerTaskOptions:nil error:error];
    }
    auto link=[MTL4RenderPipelineDynamicLinkingDescriptor new];
    link.vertexLinkingDescriptor.preloadedLibraries=objc_getAssociatedObject(pipeline,&vertexPreloadKey4) ?: @[];
    auto vertex=combine(objc_getAssociatedObject(pipeline,&vertexBinaryKey4),vertices);
    if (!vertex) return nil;
    link.vertexLinkingDescriptor.binaryLinkedFunctions=vertex;
    link.fragmentLinkingDescriptor.binaryLinkedFunctions=combined;
    link.fragmentLinkingDescriptor.preloadedLibraries=objc_getAssociatedObject(pipeline,&preloadKey4) ?: @[];
    return [recipe.compiler newRenderPipelineStateWithDescriptor:[recipe.descriptor copy]
             dynamicLinkingDescriptor:link compilerTaskOptions:nil error:error];
}
}

@implementation xMetal4Compiler

- (id<MTLLibrary>)newLibraryWithDescriptor:(MTL4LibraryDescriptor *)d error:(NSError **)error
{
    if (error) *error=nil;
    if (!d.source.length || ![_device respondsToSelector:@selector(newLibraryWithSource:options:error:)])
        return compileError4(error,@"Runtime Metal source compiler unavailable or missing source");
    auto lib=[(id<MTLDevice>)_device newLibraryWithSource:d.source options:d.options error:error];
    if (d.name.length) lib.label=d.name;
    return lib;
}
- (id<MTL4CompilerTask>)newLibraryWithDescriptor:(MTL4LibraryDescriptor *)d completionHandler:(MTLNewLibraryCompletionHandler)block
{
    require4(block!=nil,@"Expected library completion");
    d=[d copy];
    return [[xMetal4CompilerTask alloc] initWithCompiler:(id)self work:^id(NSError **error) {
        return [self newLibraryWithDescriptor:d error:error];
    } callback:^(id result,NSError *e) { block(result,e); }];
}

- (id<MTLComputePipelineState>)newComputePipelineStateWithDescriptor:(MTL4ComputePipelineDescriptor *)d
    dynamicLinkingDescriptor:(MTL4PipelineStageDynamicLinkingDescriptor *)link
    compilerTaskOptions:(MTL4CompilerTaskOptions *)options error:(NSError **)error
{
    if (error) *error=nil;
    if (![d isKindOfClass:MTL4ComputePipelineDescriptor.class] || !supported4(d) || !archive4::valid(_device,options) ||
        (link && (_strictArchive || _pipelineDataSetSerializer || options.lookupArchives.count)) ||
        (d.supportBinaryLinking && (_strictArchive || _pipelineDataSetSerializer ||
            options.lookupArchives.count || linked4(d.staticLinkingDescriptor))) ||
        NSUInteger(d.supportIndirectCommandBuffers)>MTL4IndirectCommandBufferSupportStateEnabled)
        return compileError4(error,@"Unsupported Metal 4 compute options or linking");
    auto function=resolve4(_device,d.computeFunctionDescriptor,error);
    if (!function) return nil;
    auto p=[MTLComputePipelineDescriptor new];
    p.computeFunction=(id)function;
    auto imports=imports4(function);
    if (!imports || (imports.count && !link))
        return compileError4(error,@"Unresolved dynamic compute imports");
    if (link) {
        auto functions=stageFunctions4(_device,link,imports,d.staticLinkingDescriptor,false,error);
        if (!functions) return nil;
        p.linkedFunctions=functions;
    } else if (linked4(d.staticLinkingDescriptor)) {
        auto links=staticFunctions4(_device,d.staticLinkingDescriptor,false,error);
        if (!links) return nil;
        p.linkedFunctions=links;
    }
    if (d.label) p.label=d.label;
    p.threadGroupSizeIsMultipleOfThreadExecutionWidth=d.threadGroupSizeIsMultipleOfThreadExecutionWidth;
    p.maxTotalThreadsPerThreadgroup=d.maxTotalThreadsPerThreadgroup;
    p.requiredThreadsPerThreadgroup=d.requiredThreadsPerThreadgroup;
    if ([d respondsToSelector:@selector(forwardProgressUsage)]) p.forwardProgressUsage=d.forwardProgressUsage;
    if ([d respondsToSelector:@selector(contentionRelief)]) p.contentionRelief=d.contentionRelief;
    if ([d respondsToSelector:@selector(optimizeForPersistentKernel)]) p.optimizeForPersistentKernel=d.optimizeForPersistentKernel;
    MTLComputePipelineReflection *reflection=nil;
    archive4::Task task;
    if (!task.begin(_pipelineDataSetSerializer,_strictArchive,options,d,function,nil,error)) return nil;
    auto state=[_device newComputePipelineStateWithDescriptor:p options:MTLPipelineOption(d.options.shaderReflection)
                                                 reflection:&reflection error:error];
    // Metal 4 inherits arguments from its own table snapshot. The native
    // command visitor checks the pipeline used by every expanded command.
    const BOOL indirect=d.supportIndirectCommandBuffers==MTL4IndirectCommandBufferSupportStateEnabled;
    if (state && p.linkedFunctions.functions.count)
        xMetalExportFragmentFunctions(state,p.linkedFunctions.functions);
    if (state && link.preloadedLibraries.count)
        objc_setAssociatedObject(state,&preloadKey4,link.preloadedLibraries,OBJC_ASSOCIATION_COPY_NONATOMIC);
    if (d.supportBinaryLinking) rememberLinks4(state,self,d,link.binaryLinkedFunctions);
    [state setSupportIndirectCommandBuffers:indirect];
    markIndirectPipeline4(state,indirect);
    if (state && reflection) objc_setAssociatedObject(state,@selector(reflection),reflection,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return task.finish(state,error);
}

- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTL4PipelineDescriptor *)desc
    dynamicLinkingDescriptor:(MTL4RenderPipelineDynamicLinkingDescriptor *)link
    compilerTaskOptions:(MTL4CompilerTaskOptions *)options error:(NSError **)error
{
    auto initial=specialize4(desc,nil);
    if (initial && (link || _strictArchive || _pipelineDataSetSerializer))
        return compileError4(error,@"Archiving or binary linking unspecialized render pipelines is unsupported");
    auto p=[self newRenderState:initial ?: desc link:link options:options error:error];
    if (p && initial) objc_setAssociatedObject(p,&specializationKey,desc,OBJC_ASSOCIATION_COPY_NONATOMIC);
    return p;
}
- (id<MTLRenderPipelineState>)newRenderPipelineStateBySpecializationWithDescriptor:(MTL4PipelineDescriptor *)desc
                            pipeline:(id<MTLRenderPipelineState>)p error:(NSError **)error
{
    auto base=(MTL4PipelineDescriptor *)objc_getAssociatedObject(p,&specializationKey);
    if (!base || p.device!=(id)_device || ![desc isKindOfClass:base.class])
        return compileError4(error,@"Expected an unspecialized pipeline and matching descriptor on this device");
    return [self newRenderState:specialize4(base,desc) link:nil options:nil error:error];
}
- (id<MTL4CompilerTask>)newRenderPipelineStateBySpecializationWithDescriptor:(MTL4PipelineDescriptor *)desc
    pipeline:(id<MTLRenderPipelineState>)p completionHandler:(MTLNewRenderPipelineStateCompletionHandler)block
{
    require4(block!=nil,@"Expected specialization completion");
    desc=[desc copy];
    return [[xMetal4CompilerTask alloc] initWithCompiler:(id)self work:^id(NSError **error) {
        return [self newRenderPipelineStateBySpecializationWithDescriptor:desc pipeline:p error:error];
    } callback:^(id result,NSError *e) { block(result,e); }];
}
- (id<MTLRenderPipelineState>)newRenderState:(MTL4PipelineDescriptor *)desc
    link:(MTL4RenderPipelineDynamicLinkingDescriptor *)link
    options:(MTL4CompilerTaskOptions *)options error:(NSError **)error
{
    if (error) *error=nil;
    if ((_strictArchive || _pipelineDataSetSerializer) && ![desc isKindOfClass:MTL4RenderPipelineDescriptor.class])
        return compileError4(error,@"Only traditional render pipelines can be archived");
    // The archive pipeline key does not describe external binary definitions.
    if (!supported4(desc) || !archive4::valid(_device,options) ||
        (link && (_strictArchive || _pipelineDataSetSerializer || options.lookupArchives.count ||
                  ![desc isKindOfClass:MTL4RenderPipelineDescriptor.class] || !renderLink4(link))))
        return compileError4(error,@"Unsupported Metal 4 render options or linking");
    const auto reflect=MTLPipelineOption(desc.options.shaderReflection);
    auto reflected=[&](id state,xMetalFunction *v,xMetalFunction *f,xMetalFunction *tile,
                       xMetalFunction *object,xMetalFunction *mesh) -> id<MTLRenderPipelineState> {
        if (state && reflect) {
            auto info=xMetalRenderReflection(v,f,tile,object,mesh,reflect,error);
            if (!info) return nil;
            objc_setAssociatedObject(state,@selector(reflection),info,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return state;
    };
    if ([desc isKindOfClass:MTL4TileRenderPipelineDescriptor.class]) {
        auto d=(MTL4TileRenderPipelineDescriptor *)desc;
        if (linked4(d.staticLinkingDescriptor) || d.supportBinaryLinking)
            return compileError4(error,@"Unsupported Metal 4 tile linking");
        auto f=resolve4(_device,d.tileFunctionDescriptor,error);
        if (!f) return nil;
        auto p=[MTLTileRenderPipelineDescriptor new];
        if (d.label) p.label=d.label;
        p.rasterSampleCount=d.rasterSampleCount;
        p.threadgroupSizeMatchesTileSize=d.threadgroupSizeMatchesTileSize;
        p.maxTotalThreadsPerThreadgroup=d.maxTotalThreadsPerThreadgroup;
        p.requiredThreadsPerThreadgroup=d.requiredThreadsPerThreadgroup;
        for (NSUInteger i=0;i<8;++i)
            if (d.colorAttachments[i].pixelFormat!=MTLPixelFormatInvalid)
                p.colorAttachments[i].pixelFormat=d.colorAttachments[i].pixelFormat;
        auto state=[_device newRenderPipelineStateWithTileDescriptor:p tileFunction:f error:error];
        return reflected(state,nil,nil,f,nil,nil);
    }
    if ([desc isKindOfClass:MTL4MeshRenderPipelineDescriptor.class]) {
        auto d=(MTL4MeshRenderPipelineDescriptor *)desc;
        if (d.supportObjectBinaryLinking || d.supportMeshBinaryLinking || d.supportFragmentBinaryLinking ||
            linked4(d.objectStaticLinkingDescriptor) || linked4(d.meshStaticLinkingDescriptor) ||
            linked4(d.fragmentStaticLinkingDescriptor) ||
            NSUInteger(d.supportIndirectCommandBuffers)>MTL4IndirectCommandBufferSupportStateEnabled ||
            NSUInteger(d.colorAttachmentMappingState)>MTL4LogicalToPhysicalColorAttachmentMappingStateInherited ||
            d.alphaToOneState!=MTL4AlphaToOneStateDisabled || d.alphaToCoverageState!=MTL4AlphaToCoverageStateDisabled)
            return compileError4(error,@"Unsupported mesh linking or raster mode");
        auto p=[MTLMeshRenderPipelineDescriptor new];
        p.objectFunction=(id)resolve4(_device,d.objectFunctionDescriptor,error);
        if (!p.objectFunction) return nil;
        p.meshFunction=(id)resolve4(_device,d.meshFunctionDescriptor,error);
        if (!p.meshFunction) return nil;
        p.fragmentFunction=(id)resolve4(_device,d.fragmentFunctionDescriptor,error);
        if (!p.fragmentFunction) return nil;
        p.label=d.label;
        p.maxTotalThreadsPerObjectThreadgroup=d.maxTotalThreadsPerObjectThreadgroup;
        p.maxTotalThreadsPerMeshThreadgroup=d.maxTotalThreadsPerMeshThreadgroup;
        p.requiredThreadsPerObjectThreadgroup=d.requiredThreadsPerObjectThreadgroup;
        p.requiredThreadsPerMeshThreadgroup=d.requiredThreadsPerMeshThreadgroup;
        p.objectThreadgroupSizeIsMultipleOfThreadExecutionWidth=d.objectThreadgroupSizeIsMultipleOfThreadExecutionWidth;
        p.meshThreadgroupSizeIsMultipleOfThreadExecutionWidth=d.meshThreadgroupSizeIsMultipleOfThreadExecutionWidth;
        p.payloadMemoryLength=d.payloadMemoryLength;
        p.supportIndirectCommandBuffers=d.supportIndirectCommandBuffers==MTL4IndirectCommandBufferSupportStateEnabled;
        p.maxTotalThreadgroupsPerMeshGrid=d.maxTotalThreadgroupsPerMeshGrid;
        p.rasterSampleCount=d.rasterSampleCount;
        p.rasterizationEnabled=d.rasterizationEnabled;
        p.maxVertexAmplificationCount=d.maxVertexAmplificationCount;
        for (NSUInteger i=0;i<8;++i) {
            auto a=d.colorAttachments[i];
            if (a.blendingState!=MTL4BlendStateDisabled) return compileError4(error,@"Mesh blend unsupported");
            p.colorAttachments[i].pixelFormat=a.pixelFormat;
            p.colorAttachments[i].writeMask=a.writeMask;
        }
        auto state=[(id<MTLDevice>)_device newRenderPipelineStateWithMeshDescriptor:p options:MTLPipelineOptionNone
                                                                        reflection:nil error:error];
        [(xMetalRenderPipelineState *)state configureMetal4Mapping:d.colorAttachmentMappingState==
                                                   MTL4LogicalToPhysicalColorAttachmentMappingStateInherited];
        markIndirectPipeline4(state,p.supportIndirectCommandBuffers);
        return reflected(state,nil,(id)p.fragmentFunction,nil,(id)p.objectFunction,(id)p.meshFunction);
    }
    auto d=(MTL4RenderPipelineDescriptor *)desc;
    if (![d isKindOfClass:MTL4RenderPipelineDescriptor.class] ||
        (d.supportVertexBinaryLinking && (_strictArchive || _pipelineDataSetSerializer ||
            options.lookupArchives.count || linked4(d.vertexStaticLinkingDescriptor))) ||
        (d.supportFragmentBinaryLinking && (_strictArchive || _pipelineDataSetSerializer ||
            options.lookupArchives.count || linked4(d.fragmentStaticLinkingDescriptor))) ||
        (linked4(d.vertexStaticLinkingDescriptor) &&
            (_strictArchive || _pipelineDataSetSerializer || options.lookupArchives.count)) ||
        NSUInteger(d.supportIndirectCommandBuffers)>MTL4IndirectCommandBufferSupportStateEnabled ||
        NSUInteger(d.colorAttachmentMappingState)>MTL4LogicalToPhysicalColorAttachmentMappingStateInherited)
        return compileError4(error,@"Unsupported Metal 4 render descriptor");
    auto v=resolve4(_device,d.vertexFunctionDescriptor,error);
    if (!v) return nil;
    auto f=resolve4(_device,d.fragmentFunctionDescriptor,error);
    if (!f) return nil;
    auto p=[MTLRenderPipelineDescriptor new];
    // Resolve each entry against its own stage. A matching name in the
    // other stage's import list must not satisfy this entry's relocation.
    for (bool vertex:{true,false}) {
        auto imports=imports4(vertex ? v : f);
        auto stage=vertex ? link.vertexLinkingDescriptor : link.fragmentLinkingDescriptor;
        auto named=vertex ? d.vertexStaticLinkingDescriptor : d.fragmentStaticLinkingDescriptor;
        if (!imports || (imports.count && !stageInputs4(stage)))
            return compileError4(error,@"Unresolved dynamic render imports");
        if (!stageInputs4(stage) && !linked4(named)) continue;
        auto functions=stageInputs4(stage) ? stageFunctions4(_device,stage,imports,named,!vertex,error) :
                                             staticFunctions4(_device,named,!vertex,error);
        if (!functions) return nil;
        if (vertex) p.vertexLinkedFunctions=functions;
        else p.fragmentLinkedFunctions=functions;
    }
    if (d.label) p.label=d.label;
    p.vertexDescriptor=d.vertexDescriptor;
    p.rasterSampleCount=d.rasterSampleCount;
    p.alphaToOneEnabled=d.alphaToOneState==MTL4AlphaToOneStateEnabled;
    p.alphaToCoverageEnabled=d.alphaToCoverageState==MTL4AlphaToCoverageStateEnabled;
    p.rasterizationEnabled=d.rasterizationEnabled;
    p.maxVertexAmplificationCount=d.maxVertexAmplificationCount;
    p.inputPrimitiveTopology=d.inputPrimitiveTopology;
    for (NSUInteger i=0;i<8;++i) {
        auto a=d.colorAttachments[i];
        if (a.blendingState!=MTL4BlendStateDisabled && a.blendingState!=MTL4BlendStateEnabled)
            return compileError4(error,@"Unspecialized blend state");
        auto b=p.colorAttachments[i];
        b.pixelFormat=a.pixelFormat;
        b.blendingEnabled=a.blendingState==MTL4BlendStateEnabled;
        b.sourceRGBBlendFactor=a.sourceRGBBlendFactor;
        b.sourceAlphaBlendFactor=a.sourceAlphaBlendFactor;
        b.destinationRGBBlendFactor=a.destinationRGBBlendFactor;
        b.destinationAlphaBlendFactor=a.destinationAlphaBlendFactor;
        b.rgbBlendOperation=a.rgbBlendOperation;
        b.alphaBlendOperation=a.alphaBlendOperation;
        b.writeMask=a.writeMask;
    }
    archive4::Task task;
    if (!task.begin(_pipelineDataSetSerializer,_strictArchive,options,d,v,f,error)) return nil;
    auto state=[_device newRenderPipelineStateWithDescriptor:p vertexFunction:v fragmentFunction:f error:error];
    [state configureMetal4Mapping:d.colorAttachmentMappingState==MTL4LogicalToPhysicalColorAttachmentMappingStateInherited];
    const BOOL indirect=d.supportIndirectCommandBuffers==MTL4IndirectCommandBufferSupportStateEnabled;
    [state configureMetal4Indirect:indirect];
    markIndirectPipeline4(state,indirect);
    if (state && link.fragmentLinkingDescriptor.preloadedLibraries.count)
        objc_setAssociatedObject(state,&preloadKey4,link.fragmentLinkingDescriptor.preloadedLibraries,
                                 OBJC_ASSOCIATION_COPY_NONATOMIC);
    if (state && (d.supportVertexBinaryLinking || d.supportFragmentBinaryLinking)) {
        // Retain both stages even when only one accepts additional symbols.
        objc_setAssociatedObject(state,&vertexPreloadKey4,link.vertexLinkingDescriptor.preloadedLibraries,
                                 OBJC_ASSOCIATION_COPY_NONATOMIC);
        objc_setAssociatedObject(state,&vertexBinaryKey4,link.vertexLinkingDescriptor.binaryLinkedFunctions,
                                 OBJC_ASSOCIATION_COPY_NONATOMIC);
        rememberLinks4(state,self,d,link.fragmentLinkingDescriptor.binaryLinkedFunctions);
    }
    return task.finish(reflected(state,v,f,nil,nil,nil),error);
}

- (id<MTLComputePipelineState>)newComputePipelineStateWithDescriptor:(MTL4ComputePipelineDescriptor *)d
    compilerTaskOptions:(MTL4CompilerTaskOptions *)options error:(NSError **)error
{
    return [self newComputePipelineStateWithDescriptor:d dynamicLinkingDescriptor:nil compilerTaskOptions:options error:error];
}
- (id<MTL4CompilerTask>)newComputePipelineStateWithDescriptor:(MTL4ComputePipelineDescriptor *)d
    compilerTaskOptions:(MTL4CompilerTaskOptions *)options completionHandler:(MTLNewComputePipelineStateCompletionHandler)block
{
    return [self newComputePipelineStateWithDescriptor:d dynamicLinkingDescriptor:nil compilerTaskOptions:options completionHandler:block];
}
- (id<MTL4CompilerTask>)newComputePipelineStateWithDescriptor:(MTL4ComputePipelineDescriptor *)d
    dynamicLinkingDescriptor:(MTL4PipelineStageDynamicLinkingDescriptor *)link
    compilerTaskOptions:(MTL4CompilerTaskOptions *)options completionHandler:(MTLNewComputePipelineStateCompletionHandler)block
{
    require4(block!=nil,@"Expected Compute completion");
    d=[d copy];
    d.options=[d.options copy];
    link=[link copy];
    options=[options copy];
    return [[xMetal4CompilerTask alloc] initWithCompiler:(id)self work:^id(NSError **error) {
        return [self newComputePipelineStateWithDescriptor:d dynamicLinkingDescriptor:link compilerTaskOptions:options error:error];
    } callback:^(id result,NSError *e) { block(result,e); }];
}

- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTL4PipelineDescriptor *)d
    compilerTaskOptions:(MTL4CompilerTaskOptions *)options error:(NSError **)error
{
    return [self newRenderPipelineStateWithDescriptor:d dynamicLinkingDescriptor:nil compilerTaskOptions:options error:error];
}
- (id<MTL4CompilerTask>)newRenderPipelineStateWithDescriptor:(MTL4PipelineDescriptor *)d
    compilerTaskOptions:(MTL4CompilerTaskOptions *)options completionHandler:(MTLNewRenderPipelineStateCompletionHandler)block
{
    return [self newRenderPipelineStateWithDescriptor:d dynamicLinkingDescriptor:nil compilerTaskOptions:options completionHandler:block];
}
- (id<MTL4CompilerTask>)newRenderPipelineStateWithDescriptor:(MTL4PipelineDescriptor *)d
    dynamicLinkingDescriptor:(MTL4RenderPipelineDynamicLinkingDescriptor *)link
    compilerTaskOptions:(MTL4CompilerTaskOptions *)options completionHandler:(MTLNewRenderPipelineStateCompletionHandler)block
{
    require4(block!=nil,@"Expected Render completion");
    d=[d copy];
    d.options=[d.options copy];
    link=[link copy];
    options=[options copy];
    return [[xMetal4CompilerTask alloc] initWithCompiler:(id)self work:^id(NSError **error) {
        return [self newRenderPipelineStateWithDescriptor:d dynamicLinkingDescriptor:link compilerTaskOptions:options error:error];
    } callback:^(id result,NSError *e) { block(result,e); }];
}
@end

@implementation xMetalDevice (Metal4Compiler)
- (id<MTL4Compiler>)newCompilerWithDescriptor:(MTL4CompilerDescriptor *)d error:(NSError **)error
{
    if (error) *error=nil;
    if (![d isKindOfClass:MTL4CompilerDescriptor.class])
        return compileError4(error,@"Expected a Metal 4 compiler descriptor");
    auto serializer=(xMetal4PipelineDataSetSerializer *)d.pipelineDataSetSerializer;
    if (serializer && (object_getClass(serializer)!=xMetal4PipelineDataSetSerializer.class || serializer.device!=self))
        return compileError4(error,@"Expected a pipeline data set serializer on this device");
    auto c=[xMetal4Compiler new];
    c.device=self;
    c.pipelineDataSetSerializer=serializer;
    c.label=d.label;
    return (id)c;
}
@end
