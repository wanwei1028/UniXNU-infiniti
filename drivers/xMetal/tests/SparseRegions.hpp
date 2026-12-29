// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import <Metal/Metal.h>
#include <array>
#include <cstdio>

// Shared by the public Apple reference and xMetal host device. Each input
// spans at least one tile boundary so the inward endpoints are ordered.
static void checkSparseRegions(id<MTLDevice> d)
{
    CHECK([d respondsToSelector:@selector(convertSparsePixelRegions:toTileRegions:withTileSize:alignmentMode:numRegions:)]);
    CHECK([d respondsToSelector:@selector(convertSparseTileRegions:toPixelRegions:withTileSize:numRegions:)]);
    std::array<MTLRegion,256> pixels{},tiles{},back{};
    for (const auto tile:{MTLSizeMake(128,128,1),MTLSizeMake(256,64,1),
                          MTLSizeMake(32,16,8),MTLSizeMake(8,4,2)}) {
        for (NSUInteger i=0;i<pixels.size();++i)
            pixels[i]=MTLRegionMake3D(i,3*i,5*i,tile.width+7*i,tile.height+13*i,tile.depth+11*i);
        for (auto mode:{MTLSparseTextureRegionAlignmentModeOutward,MTLSparseTextureRegionAlignmentModeInward}) {
            [d convertSparsePixelRegions:pixels.data() toTileRegions:tiles.data() withTileSize:tile
                           alignmentMode:mode numRegions:pixels.size()];
            [d convertSparseTileRegions:tiles.data() toPixelRegions:back.data() withTileSize:tile numRegions:tiles.size()];
            auto check=[&](NSUInteger pitch,NSUInteger p,NSUInteger n,NSUInteger t,NSUInteger m,
                           NSUInteger aligned,NSUInteger size) {
                const bool out=mode==MTLSparseTextureRegionAlignmentModeOutward;
                CHECK(aligned==t*pitch && size==m*pitch);
                const auto first=out ? (p/pitch)*pitch : (p+pitch-1)/pitch*pitch;
                const auto last=out ? (p+n+pitch-1)/pitch*pitch : (p+n)/pitch*pitch;
                CHECK(aligned==first && size==last-first);
            };
            for (NSUInteger i=0;i<pixels.size();++i) {
                const auto p=pixels[i],t=tiles[i],b=back[i];
                check(tile.width,p.origin.x,p.size.width,t.origin.x,t.size.width,b.origin.x,b.size.width);
                check(tile.height,p.origin.y,p.size.height,t.origin.y,t.size.height,b.origin.y,b.size.height);
                check(tile.depth,p.origin.z,p.size.depth,t.origin.z,t.size.depth,b.origin.z,b.size.depth);
            }
        }
    }
    std::puts("PASS 2048 inward/outward sparse regions and 2048 inverse conversions across 4 tile shapes");
}
