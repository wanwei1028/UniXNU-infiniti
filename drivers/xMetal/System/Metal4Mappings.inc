// SPDX-License-Identifier: BSD-2-Clause-Patent
namespace sparse4 {
struct Change {
    NSUInteger destination,source;
    Page page{};
};
}

@interface xMetalSparseMapping : NSObject <xMetalRecordedWork> {
@public
    xMetal4SparseResource *source,*destination;
    std::vector<sparse4::Change> changes;
}
@end

@implementation xMetalSparseMapping
- (IOReturn)appendToBatch:(Session::Batch &)batch
{
    (void)batch;
    @synchronized (destination.device) {
        // A queue wait or an earlier mapping can change the source after
        // encoding. Snapshot at execution, before publishing any destination.
        if (source) for (auto &change:changes) change.page=source->pages[change.source];
        for (auto &change:changes) destination->pages[change.destination]=std::move(change.page);
    }
    return kIOReturnSuccess;
}
@end

namespace sparse4 {
struct Plan {
    xMetalSparseMapping *work=[xMetalSparseMapping new];
    xMetalHeap *heap;
    std::vector<NSUInteger> offsets;
    std::set<NSUInteger> destinations;
    Plan(xMetalDevice *device,id dst,id src,id backing,Class type,NSUInteger count,bool copy)
        :heap((xMetalHeap *)backing)
    {
        require4(object_getClass(dst)==type && [(xMetal4SparseResource *)dst device]==device,
                 @"Expected a placement sparse resource on this queue's device");
        work->destination=dst;
        auto page=work->destination.pageBytes;
        require4(count && count<=work->destination->pages.size(),@"Invalid sparse mapping count");
        if (copy) {
            require4(object_getClass(src)==type && [(xMetal4SparseResource *)src device]==device &&
                     [(xMetal4SparseResource *)src pageBytes]==page,@"Incompatible sparse mapping source");
            work->source=src;
        } else if (heap) {
            require4(object_getClass(heap)==xMetalHeap.class && heap.device==device &&
                     heap.type==MTLHeapTypePlacement && heap.storageMode==MTLStorageModePrivate &&
                     heap.sparsePageBytes>=page,@"Incompatible placement sparse heap");
        }
    }

    void add(NSUInteger dst,NSUInteger src,MTLSparseTextureMappingMode mode)
    {
        require4(destinations.insert(dst).second,@"Overlapping sparse mapping updates");
        auto &change=work->changes.emplace_back(Change{dst,src});
        if (work->source) return;
        require4(mode==MTLSparseTextureMappingModeMap || mode==MTLSparseTextureMappingModeUnmap,
                 @"Invalid sparse mapping mode");
        if (mode==MTLSparseTextureMappingModeUnmap) return;
        auto bytes=work->destination.pageBytes;
        require4(heap && src<heap.size/bytes,@"Missing or out-of-range sparse heap page");
        change.page.heap=heap;
        offsets.push_back(src*bytes);
    }
    void buffer(NSRange range,NSUInteger offset,MTLSparseTextureMappingMode mode)
    {
        const bool copy=work->source!=nil;
        auto dst=copy ? offset : range.location,src=copy ? range.location : offset;
        require4(bounds(dst,range.length,work->destination.columns) &&
                 (!copy || bounds(src,range.length,work->source.columns)) &&
                 (copy || mode==MTLSparseTextureMappingModeUnmap || bounds(src,range.length,heap.size/work->destination.pageBytes)),
                 @"Invalid sparse buffer tile range");
        for (NSUInteger i=0;i<range.length;++i)
            add(dst+i,mode==MTLSparseTextureMappingModeUnmap ? 0 : src+i,mode);
    }
    void texture(MTLRegion region,MTLOrigin target,NSUInteger offset,MTLSparseTextureMappingMode mode,
                 NSUInteger level,NSUInteger slice,NSUInteger fromLevel=0,NSUInteger fromSlice=0)
    {
        auto image=(xMetal4SparseTexture *)work->destination;
        auto fromImage=(xMetal4SparseTexture *)work->source;
        const bool copy=fromImage!=nil;
        const bool volume=image.textureType==MTLTextureType3D;
        const bool fromVolume=copy && fromImage.textureType==MTLTextureType3D;
        require4(level<image.mipmapLevelCount && slice<(volume ? 1 : image.slices) &&
                 (!copy || (fromLevel<fromImage.mipmapLevelCount && fromSlice<(fromVolume ? 1 : fromImage.slices))),
                 @"Invalid sparse level or slice");
        const auto &to=image->planes[level];
        const auto &fromPlane=copy ? fromImage->planes[fromLevel] : to;
        auto dst=copy ? target : region.origin;
        auto src=region.origin;
        auto size=region.size;
        require4(bounds(dst.z,size.depth,extent(image.depth,level)) &&
                 (!copy || bounds(src.z,size.depth,extent(fromImage.depth,fromLevel))) &&
                 bounds(dst.x,size.width,to.cols) && bounds(dst.y,size.height,to.rows) &&
                 (!copy || (bounds(src.x,size.width,fromPlane.cols) && bounds(src.y,size.height,fromPlane.rows))) &&
                 (copy || mode==MTLSparseTextureMappingModeUnmap ||
                  bounds(offset,size.width*size.height*size.depth,heap.size/work->destination.pageBytes)),
                 @"Invalid sparse texture tile region");
        for (NSUInteger z=0;z<size.depth;++z) for (NSUInteger y=0;y<size.height;++y)
            for (NSUInteger x=0;x<size.width;++x) {
                auto from=copy ? fromPlane.page(src.x+x,src.y+y,fromVolume ? src.z+z : fromSlice) :
                          mode==MTLSparseTextureMappingModeMap ? offset+(z*size.height+y)*size.width+x : 0;
                add(to.page(dst.x+x,dst.y+y,volume ? dst.z+z : slice),from,mode);
            }
    }
    xMetalSparseMapping *finish()
    {
        if (!offsets.empty()) {
            std::vector<std::shared_ptr<Buffer>> pages;
            require4([heap reserveSparsePages:offsets bytes:work->destination.pageBytes output:pages],
                     @"Unable to reserve sparse heap pages");
            size_t i=0;
            for (auto &c:work->changes) if (c.page.heap) c.page.storage=std::move(pages[i++]);
        }
        return work;
    }
};
}

@implementation xMetal4CommandQueue (SparseMappings)
- (void)enqueueSparseMapping:(xMetalSparseMapping *)work
{
    @synchronized (self) {
        auto cmd=[_queue commandBuffer];
        require4(cmd!=nil,@"Unable to acquire a sparse mapping queue slot");
        [self applyWaits:cmd];
        [cmd beginNativeEncoding];
        [cmd recordQueueBarrier];
        [cmd recordWork:work error:kIOReturnSuccess];
        [cmd endNativeEncoding];
        [cmd commit];
    }
}
- (void)copyBufferMappingsFromBuffer:(id<MTLBuffer>)src toBuffer:(id<MTLBuffer>)dst
                          operations:(const MTL4CopySparseBufferMappingOperation *)ops count:(NSUInteger)count
{
    require4(ops,@"Missing sparse buffer mapping operations");
    try {
        sparse4::Plan plan(_device,dst,src,nil,xMetal4SparseBuffer.class,count,true);
        for (NSUInteger i=0;i<count;++i)
            plan.buffer(ops[i].sourceRange,ops[i].destinationOffset,MTLSparseTextureMappingModeMap);
        [self enqueueSparseMapping:plan.finish()];
    } catch (const std::bad_alloc &) { require4(false,@"Sparse buffer mapping allocation failed"); }
}
- (void)copyTextureMappingsFromTexture:(id<MTLTexture>)src toTexture:(id<MTLTexture>)dst
                            operations:(const MTL4CopySparseTextureMappingOperation *)ops count:(NSUInteger)count
{
    require4(ops,@"Missing sparse texture mapping operations");
    try {
        sparse4::Plan plan(_device,dst,src,nil,xMetal4SparseTexture.class,count,true);
        require4(src.pixelFormat==dst.pixelFormat,@"Incompatible sparse texture formats");
        for (NSUInteger i=0;i<count;++i) {
            const auto &op=ops[i];
            plan.texture(op.sourceRegion,op.destinationOrigin,0,MTLSparseTextureMappingModeMap,
                         op.destinationLevel,op.destinationSlice,op.sourceLevel,op.sourceSlice);
        }
        [self enqueueSparseMapping:plan.finish()];
    } catch (const std::bad_alloc &) { require4(false,@"Sparse texture mapping allocation failed"); }
}
- (void)updateBufferMappings:(id<MTLBuffer>)buffer heap:(id<MTLHeap>)heap
                  operations:(const MTL4UpdateSparseBufferMappingOperation *)ops count:(NSUInteger)count
{
    require4(ops,@"Missing sparse buffer mapping operations");
    try {
        sparse4::Plan plan(_device,buffer,nil,heap,xMetal4SparseBuffer.class,count,false);
        for (NSUInteger i=0;i<count;++i) plan.buffer(ops[i].bufferRange,ops[i].heapOffset,ops[i].mode);
        [self enqueueSparseMapping:plan.finish()];
    } catch (const std::bad_alloc &) { require4(false,@"Sparse buffer mapping allocation failed"); }
}
- (void)updateTextureMappings:(id<MTLTexture>)texture heap:(id<MTLHeap>)heap
                   operations:(const MTL4UpdateSparseTextureMappingOperation *)ops count:(NSUInteger)count
{
    require4(ops,@"Missing sparse texture mapping operations");
    try {
        sparse4::Plan plan(_device,texture,nil,heap,xMetal4SparseTexture.class,count,false);
        for (NSUInteger i=0;i<count;++i) {
            const auto &op=ops[i];
            plan.texture(op.textureRegion,{},op.heapOffset,op.mode,op.textureLevel,op.textureSlice);
        }
        [self enqueueSparseMapping:plan.finish()];
    } catch (const std::bad_alloc &) { require4(false,@"Sparse texture mapping allocation failed"); }
}
@end
