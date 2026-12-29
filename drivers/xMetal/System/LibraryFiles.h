// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import "xMetalLibrary.h"

NS_ASSUME_NONNULL_BEGIN
NSArray<NSString *> *_Nullable xMetalArchiveEntries(NSURL *url);
@interface xMetalDevice (LibraryFiles)
- (nullable xMetalLibrary *)newLibraryWithURL:(NSURL *)url error:(NSError *_Nullable *_Nullable)error;
- (nullable xMetalLibrary *)newLibraryWithFile:(NSString *)file error:(NSError *_Nullable *_Nullable)error;
- (nullable xMetalLibrary *)newDefaultLibraryWithBundle:(NSBundle *)bundle error:(NSError *_Nullable *_Nullable)error;
- (nullable xMetalLibrary *)newDefaultLibrary;
@end
NS_ASSUME_NONNULL_END
