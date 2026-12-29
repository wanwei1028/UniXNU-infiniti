// SPDX-License-Identifier: BSD-2-Clause-Patent
- (MTLShaderValidation)shaderValidation { return MTLShaderValidationDisabled; }
- (NSUInteger)maxTotalThreadsPerThreadgroup { return 0; }
- (BOOL)threadgroupSizeMatchesTileSize { return NO; }
- (MTLSize)requiredThreadsPerTileThreadgroup { return {}; }
