// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "Metal4MLLibrary.h"
#if __has_include("xMetalLearningLib.inc")
#include "xMetalLearningLib.inc"
#endif

// ML needs exclusive heap slots. The public placement API also permits
// exact aliases, which could overwrite a live input or a previous dispatch.
@interface xMetalHeap (MLWorkingStorage)
- (xMetalBuffer *)newStorageWithLength:(NSUInteger)length options:(MTLResourceOptions)options
                               offset:(NSUInteger)offset privateImage:(BOOL)privateImage;
@end

namespace ml4 {
using namespace xmetal::ml;
MTLTensorExtents *dimensions(const Tensor &t)
{
    NSInteger values[8]{};
    for (size_t i=0;i<t.shape.size();++i) values[i]=t.shape[t.shape.size()-1-i];
    return [[MTLTensorExtents alloc] initWithRank:t.shape.size() values:values];
}
bool compatible(MTLTensorExtents *dims,const Tensor &t)
{
    if (dims.rank!=t.shape.size()) return false;
    for (size_t i=0;i<t.shape.size();++i)
        if ([dims extentAtDimensionIndex:i]!=t.shape[t.shape.size()-1-i]) return false;
    return true;
}
MTLTensorDataType format(const Tensor &t) {
    return t.bits==16?MTLTensorDataTypeFloat16:MTLTensorDataTypeFloat32;
}
constexpr NSUInteger parameterStride=sizeof(Parameters);
struct Operand {xMetalBuffer *storage=nil;NSUInteger offset=0;};
struct Layer {unsigned output;NSUInteger temporary,offset;};
}

@interface xMetal4MLBinding : NSObject <MTLTensorBinding>
@property(nonatomic,readonly) NSString *name;
@property(nonatomic,readonly) NSUInteger index;
@property(nonatomic,readonly) MTLBindingAccess access;
@property(nonatomic,readonly) MTLTensorDataType tensorDataType;
@property(nonatomic,readonly) MTLTensorExtents *dimensions;
@end
@implementation xMetal4MLBinding
- (instancetype)initWithTensor:(const xmetal::ml::Tensor &)t index:(NSUInteger)index output:(BOOL)output
{
    if ((self=[super init])) {
        _name=[NSString stringWithUTF8String:t.name.c_str()];
        _index=index;
        _access=output?MTLBindingAccessWriteOnly:MTLBindingAccessReadOnly;
        _tensorDataType=ml4::format(t);
        _dimensions=ml4::dimensions(t);
        if (!_name || !_dimensions) return nil;
    }
    return self;
}
- (MTLBindingType)type {return MTLBindingTypeTensor;}
- (MTLDataType)indexType {return MTLDataTypeUInt;}
- (BOOL)isUsed {return YES;}
- (BOOL)isArgument {return NO;}
- (NSArray<MTLTensorAuxiliaryPlaneType *> *)auxiliaryPlanes {return @[];}
@end

@interface xMetal4MLReflection : MTL4MachineLearningPipelineReflection
- (instancetype)initWithBindings:(NSArray *)bindings;
@end
@implementation xMetal4MLReflection {
    NSArray *_items;
}
- (instancetype)initWithBindings:(NSArray *)bindings
{
    if ((self=[super init])) _items=[bindings copy];
    return self;
}
- (NSArray *)bindings {return _items;}
@end

@interface xMetal4MachineLearningPipelineState : NSObject <MTL4MachineLearningPipelineState>
@property(nonatomic,readonly) id<MTLDevice> device;
@property(nonatomic,readonly) NSString *label;
@property(nonatomic,readonly) MTL4MachineLearningPipelineReflection *reflection;
@property(nonatomic,readonly) NSUInteger intermediatesHeapSize;
@property(nonatomic,readonly) NSUInteger allocatedSize;
@end
@implementation xMetal4MachineLearningPipelineState {
    std::shared_ptr<const xmetal::ml::Program> _graph;
    std::vector<ml4::Operand> _constants;
    std::vector<ml4::Layer> _layers;
    xMetalComputePipelineState *_pipelines[2];
}
@synthesize device=_device, label=_label, reflection=_reflection;
@synthesize intermediatesHeapSize=_intermediatesHeapSize, allocatedSize=_allocatedSize;

- (instancetype)initWithDevice:(xMetalDevice *)device descriptor:(MTL4MachineLearningPipelineDescriptor *)d
                          error:(NSError **)error
{
    using V=xmetal::ml::Value;
    if (error) *error=nil;
    if (!(self=[super init])) return nil;
    if (![d isKindOfClass:MTL4MachineLearningPipelineDescriptor.class] || !supported4(d,nil) ||
        ![d.machineLearningFunctionDescriptor isKindOfClass:MTL4LibraryFunctionDescriptor.class])
        return compileError4(error,@"Expected a Metal ML library function");
    auto entry=(MTL4LibraryFunctionDescriptor *)d.machineLearningFunctionDescriptor;
    auto library=(xMetal4MLLibrary *)entry.library;
    if (object_getClass(library)!=xMetal4MLLibrary.class || library.device!=(id)device ||
        ![entry.name isEqual:@"main"] || !library->_program)
        return compileError4(error,@"Expected main in a Metal ML package on this device");
    _device=(id)device;
    _label=[d.label copy];
    _graph=library->_program;
    const auto &sig=_graph->signature;
    auto bindings=[NSMutableArray array];
    for (NSUInteger i=0;i<31;++i) {
        MTLTensorExtents *requested=[d inputDimensionsAtBufferIndex:i];
        if (requested && (i>=sig.inputs.size() || !ml4::compatible(requested,sig.inputs[i])))
            return compileError4(error,@"Unexpected ML input dimensions");
    }
    if (d.options.shaderReflection) {
        for (auto list:{&sig.inputs,&sig.outputs}) for (auto &t:*list) {
            auto b=[[xMetal4MLBinding alloc] initWithTensor:t index:bindings.count output:list==&sig.outputs];
            if (!b) return compileError4(error,@"Invalid tensor binding");
            [bindings addObject:b];
        }
        _reflection=[[xMetal4MLReflection alloc] initWithBindings:bindings];
        if (!_reflection) return compileError4(error,@"Could not create ML reflection");
    }
    xMetalLibrary *kernels=nil;
#if __has_include("xMetalLearningLib.inc")
    auto bytes=dispatch_data_create(kXMetalLearningMetallib,sizeof(kXMetalLearningMetallib),
                                    nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    kernels=[device newLibraryWithData:bytes error:error];
#endif
    if (!kernels) return compileError4(error,@"ML compute kernels are unavailable");
    try {
        const auto &values=_graph->values;
        _constants.resize(values.size());
        std::vector<bool> returned(values.size());
        for (auto index:_graph->outputs) {
            if (returned[index] || values[index].op<=V::Constant)
                return compileError4(error,@"Expected distinct computed ML outputs");
            returned[index]=true;
        }
        for (unsigned i=unsigned(sig.inputs.size());i<values.size();++i) {
            auto &v=values[i];
            if (v.op==V::Constant) {
                if (v.axisConstant) continue; // Lowered into the reduction parameter block.
                auto b=[device newBufferWithLength:(v.bytes()+3u)&~3u options:MTLResourceStorageModeShared];
                if (!b.contents) return compileError4(error,@"ML weights allocation failed",MTLLibraryErrorInternal);
                memcpy(b.contents,v.data.data(),v.bytes());
                if (b.length>v.bytes()) memset(static_cast<uint8_t *>(b.contents)+v.bytes(),0,b.length-v.bytes());
                _constants[i].storage=b;
                _allocatedSize+=b.allocatedSize;
                continue;
            }
            if (v.op<V::Add || v.op>V::AvgPool2D || (v.bits!=16 && v.bits!=32) ||
                v.x>=i || v.y>=i || !v.elements || v.params.count!=v.elements ||
                v.params.operation!=uint32_t(v.op))
                return compileError4(error,@"Unsupported ML operation or operand");
            auto &ps=_pipelines[v.bits==16];
            if (!ps) {
                auto f=[kernels newFunctionWithName:v.bits==16?@"xmetal_network_f16":@"xmetal_network_f32"];
                ps=[device newComputePipelineStateWithFunction:f error:error];
                if (!ps) return nil;
                _allocatedSize+=ps.allocatedSize;
            }
            // General compute spans run from each bound offset to the
            // end of its BO. Never alias a writable result with parameters
            // or an earlier activation in that dispatch.
            NSUInteger temporary=0,offset=_intermediatesHeapSize;
            if (!returned[i]) {
                temporary=(v.bytes()+3u)&~3u;
                // Both heap modes use the same page-sized slots. Sizing
                // private storage does not require coherent CPU imports.
                auto span=[device heapBufferSizeAndAlignWithLength:temporary options:MTLResourceStorageModePrivate];
                if (!span.size || !span.align || offset%span.align || span.size>NSUIntegerMax-offset)
                    return compileError4(error,@"Unsupported ML activation size");
                _intermediatesHeapSize+=span.size;
            }
            _layers.push_back({i,temporary,offset});
        }
        if (_layers.empty() || _layers.size()>device.maxBufferLength/ml4::parameterStride)
            return compileError4(error,@"ML parameter storage is unsupported");
        // A placement heap is mandatory even without intermediate values.
        // Report a usable minimum, as observed on Apple Metal (M1 Pro).
        if (!_intermediatesHeapSize) _intermediatesHeapSize=64;
    } catch (const std::bad_alloc &) {
        return compileError4(error,@"ML compilation ran out of memory",MTLLibraryErrorInternal);
    }
    return self;
}

- (BOOL)pinPrograms:(xmetal::driver::BorrowedResources::Programs &)programs
{
    for (auto ps:_pipelines) if (ps && ![ps pinPrograms:programs]) return NO;
    return YES;
}
- (BOOL)encode:(xMetalCommandBuffer *)cmd bindings:(const Metal4Bindings &)bindings
          heap:(xMetalHeap *)heap resident:(NSSet *)residents
{
    if (![residents containsObject:heap]) return NO;
    const auto &sig=_graph->signature;
    const auto &values=_graph->values;
    try {
        auto operands=_constants;
        for (unsigned i=0;i<sig.inputs.size()+sig.outputs.size();++i) {
            bool input=i<sig.inputs.size();
            unsigned ordinal=input?i:i-unsigned(sig.inputs.size());
            auto &t=input?sig.inputs[ordinal]:sig.outputs[ordinal];
            auto index=input?i:_graph->outputs[ordinal];
            auto tensor=(xMetalTensor *)xMetalResolveResourceID(cmd.device,bindings.resources[i]);
            if (object_getClass(tensor)!=xMetalTensor.class || tensor.device!=_device ||
                ![residents containsObject:tensor] || tensor.isAliasable || !(tensor.usage&MTLTensorUsageMachineLearning) ||
                tensor.dataType!=ml4::format(t) || !ml4::compatible(tensor.dimensions,t) ||
                !tensor->_storage.backing || tensor->_layout.bytes!=values[index].bytes()) return NO;
            NSUInteger stride=1;
            for (unsigned j=0;j<tensor->_layout.rank;++j) {
                if (tensor->_layout.step[j]!=stride) return NO;
                stride*=tensor->_layout.size[j];
            }
            auto &target=operands[index];
            target={tensor->_storage,tensor.bufferOffset};
            auto addr=target.storage.gpuAddress+target.offset;
            if (!addr || addr%4) return NO;
            if (!input) for (unsigned j=0;j<i;++j) {
                auto other=j<sig.inputs.size()?j:_graph->outputs[j-sig.inputs.size()];
                const auto &prior=operands[other];
                auto start=prior.storage.gpuAddress+prior.offset;
                if (addr<start+values[other].bytes() && start<addr+values[index].bytes()) return NO;
            }
        }
        // Keep CPU-written parameters outside the intermediate heap. A
        // private activation has no CPU mapping, and each dispatch owns its
        // immutable parameters even when the same heap is used again.
        auto arena=[cmd.device newBufferWithLength:ml4::parameterStride*_layers.size() options:MTLResourceStorageModeShared];
        if (!arena.contents) return NO;
        NSUInteger paramsOffset=0;
        for (auto &layer:_layers) {
            if (layer.temporary) {
                auto buffer=[heap newStorageWithLength:layer.temporary options:heap.resourceOptions
                                                offset:layer.offset privateImage:NO];
                if (!buffer) return NO;
                operands[layer.output]={buffer,0};
            }
            const auto &params=values[layer.output].params;
            memcpy(static_cast<uint8_t *>(arena.contents)+paramsOffset,&params,sizeof(params));
            paramsOffset+=ml4::parameterStride;
        }
        paramsOffset=0;
        for (auto &layer:_layers) {
            auto &v=values[layer.output];
            auto encoder=[cmd computeCommandEncoder];
            [cmd recordQueueBarrier];
            [encoder setComputePipelineState:_pipelines[v.bits==16]];
            unsigned slot=0;
            for (auto n:{v.x,v.y,layer.output}) {
                auto &operand=operands[n];
                [encoder setBuffer:operand.storage offset:operand.offset atIndex:slot++];
            }
            [encoder setBuffer:arena offset:paramsOffset atIndex:3];
            uint32_t threads=64;
            while ((v.elements+threads-1)/threads>UINT16_MAX) threads*=2;
            if (threads>_pipelines[v.bits==16].maxTotalThreadsPerThreadgroup) return NO;
            [encoder dispatchThreadgroups:MTLSizeMake((v.elements+threads-1)/threads,1,1)
                     threadsPerThreadgroup:MTLSizeMake(threads,1,1)];
            [encoder endEncoding];
            paramsOffset+=ml4::parameterStride;
        }
    } catch (const std::bad_alloc &) {return NO;}
    return YES;
}
@end
