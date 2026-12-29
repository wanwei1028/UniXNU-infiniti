// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import "../xMetal.h"

xMetalBuffer *xMetalVisibleTableBuffer(id value,id pipeline,MTLRenderStages stage);
bool xMetalTableResource(id value);
bool xMetalAcceptBinding(xMetalDevice *device,id value,MTLDataType type,MTLRenderStages stage);
void xMetalExportVertexFunctions(id pipeline,NSArray *functions);
void xMetalExportFragmentFunctions(id pipeline,NSArray *functions);
