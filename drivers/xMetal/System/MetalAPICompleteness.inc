// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "LibraryFiles.h"
#include "xMetalRateMap.hpp"
namespace {
id apiError(NSError **out,NSErrorDomain domain,NSInteger code,NSString *reason)
{
    if (out) *out=[NSError errorWithDomain:domain code:code userInfo:@{NSLocalizedDescriptionKey:reason}];
    return nil;
}
}

#include "Metal4MachineLearning.inc"

@interface xMetal4MachineLearningCommandEncoder : xMetal4CommandEncoder <MTL4MachineLearningCommandEncoder>
@end
@implementation xMetal4MachineLearningCommandEncoder {
    id<MTL4MachineLearningPipelineState> _pipeline;
    xMetal4ArgumentTable *_table;
}
@synthesize label=_mlLabel;
- (MTLStages)supportedStages { return MTLStageMachineLearning; }
#include "Metal4EncoderCommands.inc"
- (void)setPipelineState:(id<MTL4MachineLearningPipelineState>)pipelineState
{
    [self active];
    require4(object_getClass(pipelineState)==xMetal4MachineLearningPipelineState.class &&
             pipelineState.device==(id)_device,@"Invalid machine learning pipeline state");
    _pipeline=pipelineState;
}
- (void)setArgumentTable:(id<MTL4ArgumentTable>)argumentTable
{
    [self active];
    require4(!argumentTable || (object_getClass(argumentTable)==xMetal4ArgumentTable.class &&
             argumentTable.device==(id)_device),@"Invalid Metal 4 argument table");
    _table=(xMetal4ArgumentTable *)argumentTable;
}
- (void)dispatchNetworkWithIntermediatesHeap:(id<MTLHeap>)heap
{
    [self active];
    auto state=(xMetal4MachineLearningPipelineState *)_pipeline;
    require4(state && _table && object_getClass(heap)==xMetalHeap.class && heap.device==(id)_device &&
             heap.type==MTLHeapTypePlacement &&
             (heap.storageMode==MTLStorageModeShared || heap.storageMode==MTLStorageModePrivate) &&
             heap.size>=state.intermediatesHeapSize,@"Expected an ML pipeline, table and sufficient placement heap");
    auto data=[_table snapshot];
    [_buffer emit:^(xMetalCommandBuffer *cmd,NSSet *resident,Metal4Replay &) {
        if (![state encode:cmd bindings:data heap:(xMetalHeap *)heap resident:resident]) {
            auto enc=[cmd computeCommandEncoder];
            [cmd recordEncoderError:kIOReturnBadArgument];
            [enc endEncoding];
        }
    }];
    _barrier=NO;
}
@end

@interface xMetalDrawable : NSObject <MTLDrawable>
@property(nonatomic,readonly) NSUInteger drawableID;
@property(nonatomic,readonly) CFTimeInterval presentedTime;
@end
@implementation xMetalDrawable {
    NSMutableArray<MTLDrawablePresentedHandler> *_handlers;
    BOOL _presented;
}
@synthesize drawableID=_drawableID, presentedTime=_presentedTime;
- (void)addPresentedHandler:(MTLDrawablePresentedHandler)block
{
    if (!block) [NSException raise:NSInvalidArgumentException format:@"Missing drawable presented handler"];
    @synchronized (self) {
        if (!_handlers) _handlers=[NSMutableArray array];
        [_handlers addObject:[block copy]];
    }
}
- (void)finishPresentAt:(CFTimeInterval)time
{
    NSArray<MTLDrawablePresentedHandler> *callbacks=nil;
    @synchronized (self) {
        if (_presented) return;
        _presented=YES;
        _presentedTime=time;
        callbacks=[_handlers copy];
        [_handlers removeAllObjects];
    }
    for (MTLDrawablePresentedHandler handler in callbacks) handler(self);
}
- (void)present { [self finishPresentAt:CFAbsoluteTimeGetCurrent()]; }
- (void)presentAtTime:(CFTimeInterval)presentationTime { [self finishPresentAt:presentationTime]; }
- (void)presentAfterMinimumDuration:(CFTimeInterval)duration
{
    [self finishPresentAt:CFAbsoluteTimeGetCurrent()+(duration>0 ? duration : 0)];
}
@end

@interface xMetalCaptureScope : NSObject <MTLCaptureScope>
@property(nonatomic,readonly) id<MTLDevice> device;
@property(nonatomic,readonly) id<MTLCommandQueue> commandQueue;
@property(nonatomic,readonly) id<MTL4CommandQueue> mtl4CommandQueue;
@property(atomic,copy) NSString *label;
- (instancetype)initWithDevice:(id<MTLDevice>)device;
@end
@implementation xMetalCaptureScope {
    BOOL _active;
}
@synthesize device=_device, commandQueue=_commandQueue, mtl4CommandQueue=_mtl4CommandQueue, label=_label;
- (instancetype)initWithDevice:(id<MTLDevice>)device
{
    if (!device || !(self=[super init])) return nil;
    _device=device;
    return self;
}
- (void)beginScope { @synchronized (self) { _active=YES; } }
- (void)endScope { @synchronized (self) { _active=NO; } }
@end

#if defined(XMETAL_DRIVER_BUNDLE)
@interface xMetalRasterizationRateMap : _MTLRasterizationRateMap <MTLRasterizationRateMap>
#else
@interface xMetalRasterizationRateMap : NSObject <MTLRasterizationRateMap>
#endif
@property(nonatomic,readonly) id<MTLDevice> device;
@property(nonatomic,readonly) NSString *label;
@property(nonatomic,readonly) MTLSize screenSize;
@property(nonatomic,readonly) MTLSize physicalGranularity;
@property(nonatomic,readonly) NSUInteger layerCount;
@property(nonatomic,readonly) MTLSizeAndAlign parameterBufferSizeAndAlign;
- (instancetype)initWithDevice:(id<MTLDevice>)device descriptor:(MTLRasterizationRateMapDescriptor *)descriptor;
@end
// Coordinate conversion and parameter buffers are usable by compute kernels.
// Render-pass rate maps still require rasterizer support.
@implementation xMetalRasterizationRateMap {
    xmetal::air::RateMap _table;
}
@synthesize device=_device, label=_label, screenSize=_screenSize;
@synthesize physicalGranularity=_physicalGranularity, layerCount=_layerCount;
@synthesize parameterBufferSizeAndAlign=_parameterBufferSizeAndAlign;
- (instancetype)initWithDevice:(id<MTLDevice>)device descriptor:(MTLRasterizationRateMapDescriptor *)descriptor
{
    if (!device || !descriptor) return nil;
#if defined(XMETAL_DRIVER_BUNDLE)
    if (!(self=[super initWithDevice:device descriptor:descriptor])) return nil;
#else
    if (!(self=[super init])) return nil;
#endif
    const auto screen=descriptor.screenSize;
    _layerCount=descriptor.layerCount;
    if (!_layerCount || _layerCount>xmetal::air::RateMap::layers ||
        !screen.width || !screen.height || screen.width>16384 || screen.height>16384) return nil;
    for (NSUInteger i=0;i<_layerCount;++i) {
        auto layer=[descriptor layerAtIndex:i];
        if (!layer) return nil;
        const auto count=layer.sampleCount;
        if (!count.width || !count.height || count.width>16384 || count.height>16384 ||
            !_table.set(i,0,screen.width,layer.horizontalSampleStorage,count.width) ||
            !_table.set(i,1,screen.height,layer.verticalSampleStorage,count.height)) return nil;
    }
    _device=device;
    _label=[descriptor.label copy];
    _screenSize=MTLSizeMake(screen.width,screen.height,0);
    _physicalGranularity=MTLSizeMake(1,1,0);
    _parameterBufferSizeAndAlign={sizeof(_table),alignof(xmetal::air::RateMap)};
    return self;
}
- (MTLSize)physicalSizeForLayer:(NSUInteger)layerIndex
{
    if (layerIndex>=_layerCount) return MTLSizeMake(0,0,0);
    constexpr auto last=xmetal::air::RateMap::segments-1;
    const auto &axis=_table.axis[layerIndex];
    return MTLSizeMake(axis[0][last].physicalEnd,axis[1][last].physicalEnd,0);
}
- (MTLCoordinate2D)mapScreenToPhysicalCoordinates:(MTLCoordinate2D)screenCoordinates forLayer:(NSUInteger)layerIndex
{
    if (layerIndex>=_layerCount) return MTLCoordinate2DMake(0,0);
    return MTLCoordinate2DMake(_table.map(layerIndex,0,screenCoordinates.x),
                               _table.map(layerIndex,1,screenCoordinates.y));
}
- (MTLCoordinate2D)mapPhysicalToScreenCoordinates:(MTLCoordinate2D)physicalCoordinates forLayer:(NSUInteger)layerIndex
{
    if (layerIndex>=_layerCount) return MTLCoordinate2DMake(0,0);
    return MTLCoordinate2DMake(_table.map(layerIndex,0,physicalCoordinates.x,true),
                               _table.map(layerIndex,1,physicalCoordinates.y,true));
}
- (void)copyParameterDataToBuffer:(id<MTLBuffer>)buffer offset:(NSUInteger)offset
{
    if (!buffer || buffer.device!=_device || buffer.storageMode!=MTLStorageModeShared ||
        !buffer.contents || offset%_parameterBufferSizeAndAlign.align || offset>buffer.length ||
        sizeof(_table)>buffer.length-offset)
        [NSException raise:NSInvalidArgumentException format:@"Invalid rasterization rate parameter buffer"];
    std::memcpy(static_cast<uint8_t *>(buffer.contents)+offset,&_table,sizeof(_table));
}
@end

@implementation xMetalDynamicLibrary {
    xMetalLibrary *_library;
}
@synthesize device=_device, installName=_installName, label=_label;
- (instancetype)initWithDevice:(xMetalDevice *)device library:(xMetalLibrary *)library
                   installName:(NSString *)installName
{
    if (!device || !library || !installName.length || !library.functionNames.count ||
        library.functionNames.count>16 || !library.catalog || library.catalog->archiveBytes()>archive4::maxBytes ||
        !(self=[super init])) return nil;
    auto definitions=[NSMutableArray array];
    for (NSString *name in library.functionNames) {
        auto f=[library newFunctionWithName:name];
        if (!f || f.functionType!=MTLFunctionTypeVisible || f.functionConstantsDictionary.count ||
            !archive4::linkInput(f)) return nil;
        [definitions addObject:f];
    }
    _definitions=[definitions copy];
    _device=(id)device;
    _library=library;
    _installName=[installName copy];
    _label=[library.label copy];
    return self;
}
- (BOOL)serializeToURL:(NSURL *)url error:(NSError **)error
{
    if (error) *error=nil;
    if (![url isKindOfClass:NSURL.class] || !url.isFileURL || !url.fileSystemRepresentation ||
        url.hasDirectoryPath || (url.host.length && [url.host caseInsensitiveCompare:@"localhost"]!=NSOrderedSame)) {
        apiError(error,MTLDynamicLibraryDomain,MTLDynamicLibraryErrorInvalidFile,@"Expected a local file URL");
        return NO;
    }
    // IR3 is emitted in the calling pipeline's resource namespace. Persist
    // portable, verified AIR and recompile it on the destination device.
    auto catalog=_library.catalog;
    NSData *data=[NSData dataWithBytes:catalog->archiveData() length:catalog->archiveBytes()];
    return [data writeToURL:url options:NSDataWritingAtomic error:error];
}
@end

@interface xMetalBinaryArchive : NSObject <MTLBinaryArchive>
@property(nonatomic,readonly) id<MTLDevice> device;
@property(atomic,copy) NSString *label;
- (instancetype)initWithDevice:(xMetalDevice *)device entries:(NSArray<NSString *> *)entries;
@end

bool xMetalValidArchives(xMetalDevice *device, NSArray<id<MTLBinaryArchive>> *archives)
{
    if (archives && ![archives isKindOfClass:NSArray.class]) return false;
    for (id<MTLBinaryArchive> archive in archives)
        if (object_getClass(archive)!=xMetalBinaryArchive.class || archive.device!=(id)device) return false;
    return true;
}

@implementation xMetalBinaryArchive {
    NSMutableArray<NSString *> *_entries;
}
@synthesize device=_device, label=_label;
- (instancetype)initWithDevice:(xMetalDevice *)device entries:(NSArray<NSString *> *)entries
{
    if (!device || !(self=[super init])) return nil;
    _device=(id)device;
    _entries=[entries mutableCopy];
    return self;
}
- (BOOL)addComputePipelineFunctionsWithDescriptor:(MTLComputePipelineDescriptor *)descriptor error:(NSError **)error
{
    if (error) *error=nil;
    if (![descriptor isKindOfClass:MTLComputePipelineDescriptor.class] || !descriptor.computeFunction) {
        apiError(error,MTLBinaryArchiveDomain,MTLBinaryArchiveErrorInvalidFile,@"Invalid compute pipeline descriptor");
        return NO;
    }
    @synchronized (self) { [_entries addObject:descriptor.computeFunction.name ?: @"compute"]; }
    return YES;
}
- (BOOL)addRenderPipelineFunctionsWithDescriptor:(MTLRenderPipelineDescriptor *)descriptor error:(NSError **)error
{
    if (error) *error=nil;
    if (![descriptor isKindOfClass:MTLRenderPipelineDescriptor.class] || !descriptor.vertexFunction) {
        apiError(error,MTLBinaryArchiveDomain,MTLBinaryArchiveErrorInvalidFile,@"Invalid render pipeline descriptor");
        return NO;
    }
    @synchronized (self) { [_entries addObject:descriptor.vertexFunction.name ?: @"render"]; }
    return YES;
}
- (BOOL)addTileRenderPipelineFunctionsWithDescriptor:(MTLTileRenderPipelineDescriptor *)descriptor error:(NSError **)error
{
    if (error) *error=nil;
    if (![descriptor isKindOfClass:MTLTileRenderPipelineDescriptor.class] || !descriptor.tileFunction) {
        apiError(error,MTLBinaryArchiveDomain,MTLBinaryArchiveErrorInvalidFile,@"Invalid tile pipeline descriptor");
        return NO;
    }
    @synchronized (self) { [_entries addObject:descriptor.tileFunction.name ?: @"tile"]; }
    return YES;
}
- (BOOL)addMeshRenderPipelineFunctionsWithDescriptor:(MTLMeshRenderPipelineDescriptor *)descriptor error:(NSError **)error
{
    if (error) *error=nil;
    if (![descriptor isKindOfClass:MTLMeshRenderPipelineDescriptor.class] || !descriptor.meshFunction) {
        apiError(error,MTLBinaryArchiveDomain,MTLBinaryArchiveErrorInvalidFile,@"Invalid mesh pipeline descriptor");
        return NO;
    }
    @synchronized (self) { [_entries addObject:descriptor.meshFunction.name ?: @"mesh"]; }
    return YES;
}
- (BOOL)addFunctionWithDescriptor:(MTLFunctionDescriptor *)descriptor library:(id<MTLLibrary>)library error:(NSError **)error
{
    if (error) *error=nil;
    if (![descriptor isKindOfClass:MTLFunctionDescriptor.class] || !descriptor.name.length ||
        object_getClass(library)!=xMetalLibrary.class || library.device!=_device) {
        apiError(error,MTLBinaryArchiveDomain,MTLBinaryArchiveErrorInvalidFile,@"Invalid function or library");
        return NO;
    }
    @synchronized (self) { [_entries addObject:[descriptor.name copy]]; }
    return YES;
}
- (BOOL)addLibraryWithDescriptor:(MTLStitchedLibraryDescriptor *)descriptor error:(NSError **)error
{
    if (error) *error=nil;
    if (![descriptor isKindOfClass:MTLStitchedLibraryDescriptor.class]) {
        apiError(error,MTLBinaryArchiveDomain,MTLBinaryArchiveErrorInvalidFile,@"Invalid stitched library descriptor");
        return NO;
    }
    apiError(error,MTLBinaryArchiveDomain,MTLBinaryArchiveErrorCompilationFailure,
             @"Stitched libraries are not supported in binary archives");
    return NO;
}
- (BOOL)serializeToURL:(NSURL *)url error:(NSError **)error
{
    if (error) *error=nil;
    if (![url isKindOfClass:NSURL.class] || !url.isFileURL) {
        apiError(error,MTLBinaryArchiveDomain,MTLBinaryArchiveErrorInvalidFile,@"Expected a file URL");
        return NO;
    }
    NSDictionary *payload;
    @synchronized (self) { payload=@{@"format":@"xMetalBinaryArchive",@"version":@1,@"entries":[_entries copy]}; }
    NSData *data=[NSPropertyListSerialization dataWithPropertyList:payload format:NSPropertyListBinaryFormat_v1_0
                                                           options:0 error:error];
    return data && [data writeToURL:url options:NSDataWritingAtomic error:error];
}
@end

static bool linkedBinary4(xMetal4BinaryFunction *binary,xMetalFunction *definition)
{
    return definition && definition.device==binary.definition.device &&
        [archive4::functionKey(definition) isEqual:archive4::functionKey(binary.definition)] &&
        [binary.input isEqualToData:archive4::linkInput(definition)];
}

@implementation xMetal4Archive
@synthesize label=_label;
- (instancetype)initWithDevice:(xMetalDevice *)device URL:(NSURL *)url error:(NSError **)error
{
    if (!(self=[super init])) return nil;
    _device=device;
    _records=archive4::openArchive(device,url);
    if (!_records) return compileError4(error,@"Invalid or incompatible Metal 4 archive",MTLLibraryErrorCompileFailure);
    return self;
}
- (id<MTL4Compiler>)strictCompiler
{
    auto compiler=[xMetal4Compiler new];
    compiler.device=_device;
    compiler.strictArchive=self;
    return (id)compiler;
}
- (id<MTL4BinaryFunction>)newBinaryFunctionWithDescriptor:(MTL4BinaryFunctionDescriptor *)descriptor
                                                    error:(NSError **)error
{
    return [self.strictCompiler newBinaryFunctionWithDescriptor:descriptor compilerTaskOptions:nil error:error];
}
- (id<MTLComputePipelineState>)newComputePipelineStateWithDescriptor:(MTL4ComputePipelineDescriptor *)descriptor
                                                               error:(NSError **)error
{
    return [self.strictCompiler newComputePipelineStateWithDescriptor:descriptor compilerTaskOptions:nil error:error];
}
- (id<MTLComputePipelineState>)newComputePipelineStateWithDescriptor:(MTL4ComputePipelineDescriptor *)descriptor
                                            dynamicLinkingDescriptor:(MTL4PipelineStageDynamicLinkingDescriptor *)link
                                                               error:(NSError **)error
{
    return [self.strictCompiler newComputePipelineStateWithDescriptor:descriptor dynamicLinkingDescriptor:link
                                                  compilerTaskOptions:nil error:error];
}
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTL4PipelineDescriptor *)descriptor
                                                             error:(NSError **)error
{
    return [self.strictCompiler newRenderPipelineStateWithDescriptor:descriptor compilerTaskOptions:nil error:error];
}
- (id<MTLRenderPipelineState>)newRenderPipelineStateWithDescriptor:(MTL4PipelineDescriptor *)descriptor
                                          dynamicLinkingDescriptor:(MTL4RenderPipelineDynamicLinkingDescriptor *)link
                                                             error:(NSError **)error
{
    return [self.strictCompiler newRenderPipelineStateWithDescriptor:descriptor dynamicLinkingDescriptor:link
                                                 compilerTaskOptions:nil error:error];
}
@end

@implementation xMetal4CommandBuffer (MachineLearning)
- (id<MTL4MachineLearningCommandEncoder>)machineLearningCommandEncoder
{
    @synchronized (self) {
        [self beginEncoder];
        auto encoder=[[xMetal4MachineLearningCommandEncoder alloc] initWithBuffer:self];
        _encoding=encoder!=nil;
        return encoder;
    }
}
@end

#include "Metal4Mappings.inc"

@interface xMetalDevice (ExtendedProtocols)
- (id<MTLDynamicLibrary>)newDynamicLibrary:(id<MTLLibrary>)library error:(NSError **)error;
- (id<MTLDynamicLibrary>)newDynamicLibraryWithURL:(NSURL *)url error:(NSError **)error;
@end

@implementation xMetal4Compiler (Extended)
- (id<MTL4BinaryFunction>)newBinaryFunctionWithDescriptor:(MTL4BinaryFunctionDescriptor *)descriptor
                                      compilerTaskOptions:(MTL4CompilerTaskOptions *)compilerTaskOptions
                                                    error:(NSError **)error
{
    if (error) *error=nil;
    if (!archive4::valid(_device,compilerTaskOptions) || ![descriptor isKindOfClass:MTL4BinaryFunctionDescriptor.class] ||
        !descriptor.functionDescriptor || descriptor.options)
        return compileError4(error,@"Invalid Metal 4 binary function descriptor");
    auto f=resolve4(_device,descriptor.functionDescriptor,error);
    if (!f) return nil;
    if (f.functionType!=MTLFunctionTypeVisible && f.functionType!=MTLFunctionTypeIntersection)
        return compileError4(error,@"Expected a visible or intersection function");
    NSString *name=descriptor.name ?: f.name;
    if (![name isKindOfClass:NSString.class] || !name.length)
        return compileError4(error,@"Empty Metal 4 binary function name");
    auto key=@{@"binaryFunction":archive4::functionKey(f),@"name":[name copy],@"specializedName":f.name};
    auto data=archive4::linkInput(f);
    if (!data) return compileError4(error,@"Missing linkable AIR symbol");
    if (_strictArchive || compilerTaskOptions.lookupArchives.count) {
        auto bytes=archive4::keyData(key);
        bool found=false;
        for (xMetal4Archive *archive in (_strictArchive ? @[_strictArchive] : compilerTaskOptions.lookupArchives)) {
            NSArray *stages=archive.records[bytes];
            if (!stages) continue;
            NSData *input=stages.firstObject[@"data"];
            if (![data isEqualToData:input]) return compileError4(error,@"Archived AIR definition differs");
            data=input;
            found=true;
            break;
        }
        if (_strictArchive && !found) return compileError4(error,@"Metal 4 binary function archive miss");
    }
    if (_pipelineDataSetSerializer) {
        NSArray *stages=(_pipelineDataSetSerializer.configuration&archive4::binaries) ?
            @[@{@"data":data,@"profile":@(unsigned(archive4::Profile::LinkAIR))}] : @[];
        if (![_pipelineDataSetSerializer record:key stages:stages])
            return compileError4(error,@"Metal 4 data set limit exceeded");
    }
    return [[xMetal4BinaryFunction alloc] initWithFunction:f name:name input:data];
}
- (id<MTL4CompilerTask>)newBinaryFunctionWithDescriptor:(MTL4BinaryFunctionDescriptor *)descriptor
                                    compilerTaskOptions:(MTL4CompilerTaskOptions *)compilerTaskOptions
                                      completionHandler:(MTL4NewBinaryFunctionCompletionHandler)completionHandler
{
    require4(completionHandler!=nil,@"Expected binary function completion handler");
    descriptor=[descriptor copy];
    compilerTaskOptions=[compilerTaskOptions copy];
    return [[xMetal4CompilerTask alloc] initWithCompiler:(id)self work:^id(NSError **error) {
        return [self newBinaryFunctionWithDescriptor:descriptor compilerTaskOptions:compilerTaskOptions error:error];
    } callback:^(id result,NSError *e) { completionHandler(result,e); }];
}
- (id<MTLDynamicLibrary>)newDynamicLibrary:(id<MTLLibrary>)library error:(NSError **)error
{
    return [_device newDynamicLibrary:library error:error];
}
- (id<MTL4CompilerTask>)newDynamicLibrary:(id<MTLLibrary>)library
                        completionHandler:(MTLNewDynamicLibraryCompletionHandler)completionHandler
{
    require4(completionHandler!=nil,@"Expected dynamic library completion handler");
    return [[xMetal4CompilerTask alloc] initWithCompiler:(id)self work:^id(NSError **error) {
        return [self newDynamicLibrary:library error:error];
    } callback:^(id result,NSError *e) { completionHandler(result,e); }];
}
- (id<MTLDynamicLibrary>)newDynamicLibraryWithURL:(NSURL *)url error:(NSError **)error
{
    return [_device newDynamicLibraryWithURL:url error:error];
}
- (id<MTL4CompilerTask>)newDynamicLibraryWithURL:(NSURL *)url
                               completionHandler:(MTLNewDynamicLibraryCompletionHandler)completionHandler
{
    require4(completionHandler!=nil,@"Expected dynamic library URL completion handler");
    url=[url copy];
    return [[xMetal4CompilerTask alloc] initWithCompiler:(id)self work:^id(NSError **error) {
        return [self newDynamicLibraryWithURL:url error:error];
    } callback:^(id result,NSError *e) { completionHandler(result,e); }];
}
- (id<MTL4MachineLearningPipelineState>)newMachineLearningPipelineStateWithDescriptor:(MTL4MachineLearningPipelineDescriptor *)descriptor
                                                                                error:(NSError **)error
{
    if (_strictArchive || _pipelineDataSetSerializer)
        return compileError4(error,@"ML pipeline serialization is unsupported");
    return [[xMetal4MachineLearningPipelineState alloc] initWithDevice:_device descriptor:descriptor error:error];
}
- (id<MTL4CompilerTask>)newMachineLearningPipelineStateWithDescriptor:(MTL4MachineLearningPipelineDescriptor *)descriptor
                                                    completionHandler:(MTL4NewMachineLearningPipelineStateCompletionHandler)completionHandler
{
    require4(completionHandler!=nil,@"Expected machine learning pipeline completion handler");
    descriptor=[descriptor copy];
    return [[xMetal4CompilerTask alloc] initWithCompiler:(id)self work:^id(NSError **error) {
        return [self newMachineLearningPipelineStateWithDescriptor:descriptor error:error];
    } callback:^(id result,NSError *e) { completionHandler(result,e); }];
}
@end

@implementation xMetalDevice (ExtendedProtocols)
- (id<MTL4Archive>)newArchiveWithURL:(NSURL *)url error:(NSError **)error
{
    if (error) *error=nil;
    return [[xMetal4Archive alloc] initWithDevice:self URL:url error:error];
}
- (id<MTLBinaryArchive>)newBinaryArchiveWithDescriptor:(MTLBinaryArchiveDescriptor *)descriptor error:(NSError **)error
{
    if (error) *error=nil;
    if (![descriptor isKindOfClass:MTLBinaryArchiveDescriptor.class])
        return apiError(error,MTLBinaryArchiveDomain,MTLBinaryArchiveErrorInvalidFile,
                        @"Invalid binary archive descriptor");
    NSURL *url=descriptor.url;
    NSArray<NSString *> *entries=@[];
    if (url) {
        entries=xMetalArchiveEntries(url);
        if (!entries) return apiError(error,MTLBinaryArchiveDomain,MTLBinaryArchiveErrorInvalidFile,
                                      @"Invalid or incompatible xMetal binary archive");
    }
    return [[xMetalBinaryArchive alloc] initWithDevice:self entries:entries];
}
- (id<MTLBuffer>)newBufferWithLength:(NSUInteger)length options:(MTLResourceOptions)options
             placementSparsePageSize:(MTLSparsePageSize)placementSparsePageSize
{
    return (id)[[xMetal4SparseBuffer alloc] initWithDevice:self length:length options:options pageSize:placementSparsePageSize];
}
- (id<MTLDynamicLibrary>)newDynamicLibrary:(id<MTLLibrary>)library error:(NSError **)error
{
    if (error) *error=nil;
    if (object_getClass(library)!=xMetalLibrary.class || library.device!=(id)self ||
        library.type!=MTLLibraryTypeDynamic)
        return apiError(error,MTLDynamicLibraryDomain,MTLDynamicLibraryErrorInvalidFile,
                        @"Expected a dynamic xMetal library on this device");
    auto lib=(xMetalLibrary *)library;
    auto result=[[xMetalDynamicLibrary alloc] initWithDevice:self library:lib installName:lib.installName];
    if (!result) return apiError(error,MTLDynamicLibraryDomain,MTLDynamicLibraryErrorCompilationFailure,
                                @"Unsupported dynamic AIR definitions");
    return result;
}
- (id<MTLDynamicLibrary>)newDynamicLibraryWithURL:(NSURL *)url error:(NSError **)error
{
    if (error) *error=nil;
    NSData *data=archive4::readFile(url,archive4::maxBytes);
    if (!data) return apiError(error,MTLDynamicLibraryDomain,MTLDynamicLibraryErrorInvalidFile,
                               @"Expected a local dynamic Metal library file");
    auto bytes=dispatch_data_create(data.bytes,data.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    auto lib=[self newLibraryWithData:bytes error:nil];
    return [self newDynamicLibrary:(id)lib error:error];
}
// Stitched libraries are implemented in System/RuntimeStitch.mm.
- (id<MTL4PipelineDataSetSerializer>)newPipelineDataSetSerializerWithDescriptor:(MTL4PipelineDataSetSerializerDescriptor *)descriptor
{
    (void)[xMetalDrawable class];
    (void)[xMetalCaptureScope class];
    return [[xMetal4PipelineDataSetSerializer alloc] initWithDevice:self descriptor:descriptor];
}
- (id<MTLRasterizationRateMap>)newRasterizationRateMapWithDescriptor:(MTLRasterizationRateMapDescriptor *)descriptor
{
    return [[xMetalRasterizationRateMap alloc] initWithDevice:(id)self descriptor:descriptor];
}
@end

namespace {
uint64_t spiAssociatedTraceID(id obj)
{
    static char key;
    @synchronized (obj) {
        NSNumber *value = objc_getAssociatedObject(obj, &key);
        if (!value) {
            value = @(xMetalNextTraceObjectID());
            objc_setAssociatedObject(obj, &key, value, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        return value.unsignedLongLongValue;
    }
}

id spiIvarObject(id obj, const char *name)
{
    if (!obj || !name) return nil;
    Ivar ivar = class_getInstanceVariable(object_getClass(obj), name);
    return ivar ? object_getIvar(obj, ivar) : nil;
}
} // namespace

@implementation xMetalRenderCommandEncoder (xMetalSPI)
- (uint64_t)globalTraceObjectID { return spiAssociatedTraceID(self); }
- (NSUInteger)getType { return 0; }
- (uint64_t)getDriverUniqueID { return spiAssociatedTraceID(self); }
- (id<MTLCommandBuffer>)commandBuffer { return (id<MTLCommandBuffer>)spiIvarObject(self, "_owner"); }
@end

@interface xMetalParallelRenderCommandEncoder : NSObject <MTLParallelRenderCommandEncoder>
@end
@implementation xMetalParallelRenderCommandEncoder (xMetalSPI)
- (uint64_t)globalTraceObjectID { return spiAssociatedTraceID(self); }
- (NSUInteger)getType { return 3; }
- (uint64_t)getDriverUniqueID { return spiAssociatedTraceID(self); }
- (id<MTLCommandBuffer>)commandBuffer
{
    id root = spiIvarObject(self, "_root");
    return (id<MTLCommandBuffer>)spiIvarObject(root, "_owner");
}
@end

@implementation xMetalTileCommandEncoder (xMetalSPI)
- (uint64_t)globalTraceObjectID { return spiAssociatedTraceID(self); }
- (NSUInteger)getType { return 4; }
- (uint64_t)getDriverUniqueID { return spiAssociatedTraceID(self); }
- (id<MTLCommandBuffer>)commandBuffer { return (id<MTLCommandBuffer>)spiIvarObject(self, "_owner"); }
@end

@implementation xMetalRenderPipelineState (xMetalSPI)
- (uint64_t)resourceIndex { return spiAssociatedTraceID(self); }
- (uint64_t)uniqueIdentifier { return spiAssociatedTraceID(self); }
- (uint64_t)gpuHandle { return [(id<MTLRenderPipelineState>)self gpuResourceID]._impl; }
@end

@implementation xMetalDepthStencilState (xMetalSPI)
- (uint64_t)resourceIndex { return spiAssociatedTraceID(self); }
- (uint64_t)uniqueIdentifier { return spiAssociatedTraceID(self); }
@end

@implementation xMetalSamplerState (xMetalSPI)
- (uint64_t)resourceIndex { return spiAssociatedTraceID(self); }
- (uint64_t)uniqueIdentifier { return spiAssociatedTraceID(self); }
- (uint64_t)gpuHandle { return self.gpuResourceID._impl; }
@end
