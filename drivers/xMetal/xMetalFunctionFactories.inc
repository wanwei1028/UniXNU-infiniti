// SPDX-License-Identifier: BSD-2-Clause-Patent
// Included in xMetalLibrary.mm. Read only public descriptor properties.
// The worker receives an independent copy even if the caller mutates
// descriptor.constantValues directly after the selector returns.
namespace {
struct FunctionRequest {
    NSString *name = nil;
    NSString *alias = nil;
    MTLFunctionConstantValues *values = nil;
    MTLFunctionOptions options = MTLFunctionOptionNone;
    bool hasArchives = false;
};

FunctionRequest captureFunction(NSString *name, NSString *alias, MTLFunctionConstantValues *values)
{
    const auto type = object_getClass(values);
    if (!type || (type != xMetalFunctionConstantValues.class && type != object_getClass([MTLFunctionConstantValues new])) ||
        ![name isKindOfClass:NSString.class] || !name.length ||
        (alias && (![alias isKindOfClass:NSString.class] || !alias.length))) return {};
    MTLFunctionConstantValues *copy = [values copy];
    if (object_getClass(copy) != type || copy == values) return {};
    return {[name copy], [alias copy], copy};
}

FunctionRequest captureFunction(xMetalDevice *device, MTLFunctionDescriptor *descriptor)
{
    if (!descriptor || object_getClass(descriptor) != object_getClass([MTLFunctionDescriptor functionDescriptor]) ||
        (descriptor.options & ~MTLFunctionOptionFailOnBinaryArchiveMiss) ||
        !xMetalValidArchives(device,descriptor.binaryArchives)) return {};
    // A descriptor with no constantValues requests specialization with
    // no assignments. Required constants must still be diagnosed.
    auto request=captureFunction(descriptor.name, descriptor.specializedName,
                                 descriptor.constantValues ?: [xMetalFunctionConstantValues new]);
    request.options=descriptor.options;
    request.hasArchives=descriptor.binaryArchives.count!=0;
    return request;
}

xMetalFunction *specialize(xMetalLibrary *library, const FunctionRequest &request, NSError **error)
{
    const bool logFailure = !(request.options & MTLFunctionOptionFailOnBinaryArchiveMiss);
    if (!request.values) {
        NSError *localErr = nil;
        fail(&localErr, MTLLibraryErrorUnsupported, @"Unsupported Metal function descriptor");
        if (logFailure)
            logSpecializeNil("descriptor", request.name, 0, localErr, "Unsupported Metal function descriptor");
        if (error) *error = localErr;
        return nil;
    }
    if (request.hasArchives && (request.options & MTLFunctionOptionFailOnBinaryArchiveMiss)) {
        auto entry=[library newFunctionWithName:request.name];
        if (!entry || entry.functionConstantsDictionary.count ||
            (request.alias && ![request.alias isEqual:request.name])) {
            fail(error, MTLLibraryErrorFunctionNotFound, @"No archived specialization for this function");
            return nil;
        }
        if (error) *error=nil;
        entry.options=request.options;
        return entry;
    }
    NSError *localErr = nil;
    auto function=[library newFunctionWithName:request.name constantValues:request.values
                               specializedName:request.alias logFailure:logFailure error:&localErr];
    if (error) *error = localErr;
    function.options=request.options;
    return function;
}

void specializeAsync(xMetalLibrary *library, FunctionRequest request, xMetalFunctionCompletion completion)
{
    if (!completion) [NSException raise:NSInvalidArgumentException format:@"Missing function completion"];
    xMetalCompileAsync(^dispatch_block_t {
        NSError *error = nil;
        auto function = specialize(library,request,&error);
        return ^{ completion(function, error); };
    });
}
}

@implementation xMetalLibrary (FunctionFactories)
- (MTLLibraryType)type { return self.installName ? MTLLibraryTypeDynamic : MTLLibraryTypeExecutable; }
- (NSString *)installName
{
    auto catalog=self.catalog;
    if (!catalog) return nil;
    auto name=xmetal::air::dynamicInstallName(catalog->archiveData(),catalog->archiveBytes());
    return name.empty() ? nil : [[NSString alloc] initWithBytes:name.data() length:name.size()
                                                      encoding:NSUTF8StringEncoding];
}
- (xMetalFunction *)newFunctionWithDescriptor:(MTLFunctionDescriptor *)descriptor error:(NSError **)error
{
    return specialize(self,captureFunction(self.device,descriptor),error);
}
- (void)newFunctionWithDescriptor:(MTLFunctionDescriptor *)descriptor completionHandler:(xMetalFunctionCompletion)completion
{
    specializeAsync(self, captureFunction(self.device,descriptor), completion);
}
- (void)newFunctionWithName:(NSString *)name constantValues:(MTLFunctionConstantValues *)values
          completionHandler:(xMetalFunctionCompletion)completion
{
    specializeAsync(self, captureFunction(name, nil, values), completion);
}
- (xMetalFunction *)newFunctionWithName:(NSString *)name
                         constantValues:(MTLFunctionConstantValues *)values
                        pipelineLibrary:(id)pipelineLibrary
                                  error:(NSError **)error
{
    (void)pipelineLibrary;
    return [self newFunctionWithName:name
                      constantValues:(values ?: [xMetalFunctionConstantValues new])
                               error:error];
}
- (void)newFunctionWithName:(NSString *)name
             constantValues:(MTLFunctionConstantValues *)values
            pipelineLibrary:(id)pipelineLibrary
          completionHandler:(xMetalFunctionCompletion)completion
{
    (void)pipelineLibrary;
    specializeAsync(self, captureFunction(name, nil, values ?: [xMetalFunctionConstantValues new]), completion);
}
@end
