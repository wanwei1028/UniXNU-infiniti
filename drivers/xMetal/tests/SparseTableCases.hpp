// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once

struct SparseTableCase {
    const char *name;
    unsigned count, samplers;
    bool colorOnly=false, direct=false;
};
inline constexpr SparseTableCase sparseCases[] = {
    {"tableRead4",4,0},
    {"tableSample4",4,1},
    {"tableRead16",16,0},
    {"tableRead17",17,0},
    {"tableSample17",17,1},
    {"tableSample32",32,1},
    {"tableRead33",33,0},
    {"tableSample33",33,1},
    {"tableDual33",33,2},
    {"tableRead64",64,0},
    {"tableSample64",64,1},
    {"tableRead65",65,0},
    {"tableSample65",65,1},
    {"tableMixed66",66,0,false,true},
    {"tableRead127",127,0},
    {"tableRead128",128,0},
    {"tableSample128",128,1},
    {"tableRead129",129,0},
    {"tableSample129",129,1},
    {"tableDual129",129,2},
    {"tableColor129",129,0,true},
    {"tableRead257",257,0},
    {"tableSample257",257,1},
    {"tableRead524288",524288,0},
};
