// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import "../RecordedWork.hpp"

const xmetal::driver::Buffer *xMetalResolveScene(xMetalDevice *,id,xmetal::driver::Session::Batch &,bool,
                                               NSMutableArray *,std::vector<const xmetal::driver::Buffer *> &);
