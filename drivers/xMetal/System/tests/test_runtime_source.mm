// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../RuntimeSource.hpp"
#include "xMetalAir.hpp"
#include <cassert>
#include <cstdio>

using namespace xmetal::driver;

static void run(id<MTLDevice> device, id<MTLLibrary> lib, uint32_t add)
{
    NSError *error = nil;
    auto function = [lib newFunctionWithName:@"increment"];
    auto pipeline = [device newComputePipelineStateWithFunction:function error:&error];
    assert(function && pipeline && !error);
    auto command = [[device newCommandQueue] commandBuffer];
    auto encoder = [command computeCommandEncoder];
    auto input = [device newBufferWithLength:1024 options:MTLResourceStorageModeShared];
    auto buffer = [device newBufferWithLength:1024 options:MTLResourceStorageModeShared];
    assert(encoder && input && buffer);
    for (uint32_t i = 0; i < 256; ++i) static_cast<uint32_t *>(input.contents)[i] = 2*i;
    std::memset(buffer.contents, 0, buffer.length);
    [encoder setComputePipelineState:pipeline];
    [encoder setBuffer:input offset:0 atIndex:0];
    [encoder setBuffer:buffer offset:0 atIndex:1];
    [encoder dispatchThreadgroups:MTLSizeMake(4,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
    [encoder endEncoding];
    [command commit];
    [command waitUntilCompleted];
    assert(command.status == MTLCommandBufferStatusCompleted && !command.error);
    for (unsigned i = 0; i < 256; ++i)
        assert(static_cast<const uint32_t *>(buffer.contents)[i] == i*2+add);
}

int main(int argc, const char **argv)
{
    @autoreleasepool {
        assert(argc == 3);
        auto device = MTLCreateSystemDefaultDevice();
        NSError *error = nil;
        NSString *source = [NSString stringWithContentsOfFile:@(argv[1]) encoding:NSUTF8StringEncoding error:&error];
        assert(source && !error);
        auto lib = [device newLibraryWithSource:source options:nil error:&error];
        assert(lib && !error && lib.device == device);
        auto data = source::archive(lib);
        assert(data && !source::archive(nil) && !source::archive([NSObject new]));
        assert(!source::reload(nil, lib, nil, &error) && error.code == MTLLibraryErrorUnsupported);
        id<MTLLibrary> loaded = source::reload(device, lib, nil, &error);
        assert(loaded && loaded.device == device && !error);
        run(device, loaded, 7);
        auto done = dispatch_semaphore_create(0);
        auto options = [MTLCompileOptions new];
        options.preprocessorMacros = @{@"INCREMENT": @13};
        [device newLibraryWithSource:source
                   options:options completionHandler:^(id<MTLLibrary> built, NSError *diagnostic) {
            NSError *failure = nil;
            id<MTLLibrary> other = source::reload(device, built, diagnostic, &failure);
            assert(other && !failure && [other.functionNames isEqual:lib.functionNames]);
            run(device, other, 13);
            dispatch_semaphore_signal(done);
        }];
        assert(!dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 10*NSEC_PER_SEC)));
        auto bad = [device newLibraryWithSource:@"kernel void (" options:nil error:&error];
        NSError *saved = error;
        assert(!bad && error && !source::reload(device, bad, saved, &error) && error == saved);
        std::printf("PASS %s runtime MSL sync/async, %lu-byte MTLB, 512 values, invalid source\n",
                    device.name.UTF8String, data.length);
        std::string why;
        auto open = [&](NSData *blob) {
            return xmetal::air::Library::open(static_cast<const uint8_t *>(blob.bytes), blob.length, why);
        };
        assert(!open(data));
        auto ios = open([NSData dataWithContentsOfFile:@(argv[2])]);
        assert(ios && ios->entries().size() == 1);
        auto shader = ios->compileBuffers(XMETAL_A840_CHIP_ID, "increment", why);
        assert(shader && shader->binary().code_bytes && shader->binary().code);
        std::printf("PASS same source iOS 27 offline MTLB -> A840 %zu bytes, macOS target rejected\n",
                    shader->binary().code_bytes);
    }
}
