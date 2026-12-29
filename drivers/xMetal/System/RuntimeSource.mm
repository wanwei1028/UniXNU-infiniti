// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "RuntimeSource.hpp"
#include "LibraryTrace.hpp"
#import "LibraryStorage.hpp"

namespace {
id adopt(xMetalDevice *device, id library, NSError *diagnostic, NSError **error)
{
    if (object_getClass(library) == xMetalLibrary.class && [(xMetalLibrary *)library device] == device) {
        if (error) *error = diagnostic;
        xmetal::libtrace::note(xmetal::libtrace::Stage::SourceReady);
        return library;
    }
    id native = xmetal::driver::source::reload((id)device, library, diagnostic, error);
    if (object_getClass(native) == xMetalLibrary.class)
        [(xMetalLibrary *)native attachCompilerReflection:library];
    xmetal::libtrace::note(native ? xmetal::libtrace::Stage::SourceReady : xmetal::libtrace::Stage::SourceFailed);
    return native;
}
}

@implementation xMetalDevice (RuntimeSource)
- (id)newLibraryWithSource:(NSString *)source options:(MTLCompileOptions *)options error:(NSError **)error
{
    xmetal::libtrace::note(xmetal::libtrace::Stage::Source);
    NSError *diagnostic = nil;
    id library = [super newLibraryWithSource:source options:options error:&diagnostic];
    return adopt(self, library, diagnostic, error);
}
- (void)newLibraryWithSource:(NSString *)source options:(MTLCompileOptions *)options
           completionHandler:(MTLNewLibraryCompletionHandler)handler
{
    if (!handler) return;
    xmetal::libtrace::note(xmetal::libtrace::Stage::Source);
    [super newLibraryWithSource:source options:options completionHandler:^(id<MTLLibrary> library, NSError *diagnostic) {
        NSError *error = nil;
        id native = adopt(self, library, diagnostic, &error);
        handler(native, error);
    }];
}
@end
