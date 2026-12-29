// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "LibraryFiles.h"
#include "LibraryTrace.hpp"
#import "LibraryStorage.hpp"
#include "BinaryArchiveMetadata.hpp"
#include <array>
#include <cstring>
#include <algorithm>
#include <cerrno>
#include <cstdlib>
#include <memory>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

namespace {
struct File {
    int fd;
    explicit File(const char *path) : fd(open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)) {}
    File(const File &) = delete;
    File &operator=(const File &) = delete;
    ~File() { if (fd >= 0) close(fd); }
    int readAt(size_t start, void *data, size_t length) const
    {
        auto *dst=static_cast<uint8_t *>(data);
        for (size_t cursor = 0; cursor < length;) {
            const auto n = pread(fd, dst + cursor, std::min<size_t>(length - cursor, 1u << 20),
                                 off_t(start + cursor));
            if (n < 0 && errno == EINTR) continue;
            if (n <= 0) return n ? errno : EIO;
            cursor += size_t(n);
        }
        return 0;
    }
};

xMetalLibrary *failure(NSError **out, MTLLibraryError code, NSString *message, int status = 0)
{
    using namespace xmetal::libtrace;
    note(code == MTLLibraryErrorFileNotFound ? Stage::MissingFile :
         code == MTLLibraryErrorUnsupported ? Stage::UnsupportedURL :
         code == MTLLibraryErrorCompileFailure ? Stage::ContainerRejected : Stage::FileIO);
    if (out) {
        NSMutableDictionary *info = [@{NSLocalizedDescriptionKey: message} mutableCopy];
        if (status) info[NSUnderlyingErrorKey] = [NSError errorWithDomain:NSPOSIXErrorDomain code:status userInfo:nil];
        *out = [NSError errorWithDomain:MTLLibraryErrorDomain code:code userInfo:info];
    }
    return nil;
}

bool sameSnapshot(const struct stat &a, const struct stat &b)
{
    return a.st_dev == b.st_dev && a.st_ino == b.st_ino && a.st_size == b.st_size &&
           a.st_mtimespec.tv_sec == b.st_mtimespec.tv_sec && a.st_mtimespec.tv_nsec == b.st_mtimespec.tv_nsec &&
           a.st_ctimespec.tv_sec == b.st_ctimespec.tv_sec && a.st_ctimespec.tv_nsec == b.st_ctimespec.tv_nsec;
}
}

NSArray<NSString *> *xMetalArchiveEntries(NSURL *url)
{
    if (![url isKindOfClass:NSURL.class] || !url.isFileURL || !url.fileSystemRepresentation ||
        (url.host.length && [url.host caseInsensitiveCompare:@"localhost"]!=NSOrderedSame)) return nil;
    File file(url.fileSystemRepresentation);
    struct stat before{}, after{};
    uint8_t prefix[32];
    if (file.fd<0 || fstat(file.fd,&before) || !S_ISREG(before.st_mode) || before.st_size<40 ||
        file.readAt(0,prefix,sizeof(prefix))) return nil;
    const bool indexed=xmetal::air::isMetalArchive(prefix,sizeof(prefix));
    if (indexed ? before.st_size>UINT32_MAX : std::memcmp(prefix,"bplist00",8)!=0) return nil;
    auto data=[NSMutableData dataWithLength:NSUInteger(before.st_size)];
    if (!data || file.readAt(0,data.mutableBytes,data.length) ||
        fstat(file.fd,&after) || !sameSnapshot(before,after)) return nil;
    if (indexed) {
        try { return binaryArchive::entries(data); }
        catch (const std::exception &) { return nil; }
    }
    NSDictionary *root=[NSPropertyListSerialization propertyListWithData:data options:NSPropertyListImmutable
                                                                  format:nullptr error:nullptr];
    if (![root isKindOfClass:NSDictionary.class] || root.count!=3 ||
        ![@"xMetalBinaryArchive" isEqual:root[@"format"]] || ![@1 isEqual:root[@"version"]] ||
        CFGetTypeID((__bridge CFTypeRef)root[@"version"])!=CFNumberGetTypeID() ||
        CFNumberIsFloatType((__bridge CFNumberRef)root[@"version"])) return nil;
    NSArray *entries=root[@"entries"];
    if (![entries isKindOfClass:NSArray.class]) return nil;
    for (NSString *name in entries) if (![name isKindOfClass:NSString.class] || !name.length) return nil;
    return entries;
}

#include "Metal4MLLibrary.inc"

@implementation xMetalDevice (LibraryFiles)
- (xMetalLibrary *)newLibraryWithURL:(NSURL *)url error:(NSError **)error
{
    if (error) *error = nil;
    xmetal::libtrace::note(xmetal::libtrace::Stage::URL);
    if (![url isKindOfClass:NSURL.class] || !url.isFileURL ||
        (url.host.length && [url.host caseInsensitiveCompare:@"localhost"] != NSOrderedSame) ||
        !url.path.length || !url.fileSystemRepresentation)
        return failure(error, MTLLibraryErrorUnsupported, @"A local Metal library file is required");

    if ([url.pathExtension isEqualToString:@"mtlpackage"] && self.chipID==XMETAL_A840_CHIP_ID) {
        xmetal::libtrace::note(xmetal::libtrace::Stage::Package);
        return (id)[[xMetal4MLLibrary alloc] initWithDevice:self package:url error:error];
    }
    if (url.hasDirectoryPath)
        return failure(error,MTLLibraryErrorUnsupported,@"Expected a Metal file or ML package");
    File file(url.fileSystemRepresentation);
    if (file.fd < 0) {
        const int status = errno;
        return failure(error, status == ENOENT || status == ENOTDIR ? MTLLibraryErrorFileNotFound :
                       MTLLibraryErrorInternal, @"Could not open the Metal library", status);
    }
    struct stat before{}, after{};
    if (fstat(file.fd, &before))
        return failure(error, MTLLibraryErrorInternal, @"Could not inspect the Metal library", errno);
    if (!S_ISREG(before.st_mode))
        return failure(error, MTLLibraryErrorUnsupported, @"A regular Metal library file is required");
    if (before.st_size < 88 || uint64_t(before.st_size) > uint64_t(PTRDIFF_MAX))
        return failure(error, MTLLibraryErrorCompileFailure, @"Invalid Metal library length");
    // Read the same open object throughout. A concurrent truncation must
    // become an error, never a fault in a file-backed mapping.
    if (self.chipID != XMETAL_A840_CHIP_ID)
        return failure(error, MTLLibraryErrorUnsupported, @"xMetal requires Adreno 840");
    using namespace xmetal::air;
    std::array<uint8_t, libraryPrefixBytes> prefix;
    if (int e = file.readAt(0, prefix.data(), prefix.size()))
        return failure(error, MTLLibraryErrorInternal, @"Incomplete Metal library header", e);
    const bool indexed = isMetalArchive(prefix.data(), prefix.size());
    LibrarySlice slice{0, size_t(before.st_size)};
    if (!indexed && !selectLibrary(prefix.data(), prefix.size(), size_t(before.st_size), slice))
        return failure(error, MTLLibraryErrorCompileFailure, @"Invalid Metal library container");
    try {
        std::vector<uint8_t> bytes(slice.size);
        const size_t known = slice.offset ? 0 : prefix.size();
        if (known) std::memcpy(bytes.data(), prefix.data(), known);
        if (int e = file.readAt(slice.offset + known, bytes.data() + known, bytes.size() - known))
            return failure(error, MTLLibraryErrorInternal, @"Incomplete AIR library read", e);
        if (fstat(file.fd, &after) || !sameSnapshot(before, after))
            return failure(error, MTLLibraryErrorInternal, @"The Metal library changed while being read");
        if (indexed) {
            if (!selectLibrary(bytes.data(), bytes.size(), bytes.size(), slice))
                return failure(error, MTLLibraryErrorCompileFailure, @"Invalid or ambiguous indexed Metal archive");
            bytes = std::vector<uint8_t>(bytes.data() + slice.offset, bytes.data() + slice.offset + slice.size);
        }
        return [[xMetalLibrary alloc] initWithDevice:self snapshot:std::move(bytes) error:error];
    } catch (const std::exception &) {
        return failure(error, MTLLibraryErrorInternal, @"Cannot allocate the AIR snapshot");
    }
}

- (xMetalLibrary *)newLibraryWithFile:(NSString *)file error:(NSError **)error
{
    if (![file isKindOfClass:NSString.class] || !file.length)
        return failure(error, MTLLibraryErrorFileNotFound, @"Missing Metal library file name");
    return [self newLibraryWithURL:[NSURL fileURLWithPath:file isDirectory:NO] error:error];
}

- (xMetalLibrary *)newDefaultLibraryWithBundle:(NSBundle *)bundle error:(NSError **)error
{
    NSURL *url = [bundle URLForResource:@"default" withExtension:@"metallib"];
    if (!url) return failure(error, MTLLibraryErrorFileNotFound, @"The bundle has no default.metallib");
    return [self newLibraryWithURL:url error:error];
}

- (xMetalLibrary *)newDefaultLibrary
{
    return [self newDefaultLibraryWithBundle:NSBundle.mainBundle error:nullptr];
}
@end
