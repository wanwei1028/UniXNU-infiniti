// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "AccelerationBVH.hpp"
#include "AccelerationDescriptors.inc"

namespace xmetal::bvh {
inline unsigned width(MTLAttributeFormat f)
{
    switch (f) {
        case MTLAttributeFormatFloat3: return 12;
        case MTLAttributeFormatFloat2: return 8;
        case MTLAttributeFormatHalf3: return 6;
        case MTLAttributeFormatHalf2: return 4;
        default: return 0;
    }
}
inline MTLAccelerationStructureSizes sizes(xMetalDevice *d,MTLAccelerationStructureDescriptor *desc)
{
    desc=shape(desc);
    constexpr NSUInteger limit=0xffffff;
    NSUInteger count=0,instances=0,payload=0;
    if (!d || !desc || (desc.usage&~(MTLAccelerationStructureUsageRefit|MTLAccelerationStructureUsagePreferFastBuild|
        MTLAccelerationStructureUsagePreferFastIntersection|MTLAccelerationStructureUsageMinimizeMemory))) return {};
    if ([desc isKindOfClass:MTLPrimitiveAccelerationStructureDescriptor.class]) {
        auto p=(MTLPrimitiveAccelerationStructureDescriptor *)desc;
        if (p.motionKeyframeCount>1 || p.geometryDescriptors.count>limit) return {};
        for (MTLAccelerationStructureGeometryDescriptor *g in p.geometryDescriptors) {
            NSUInteger n;
            if ([g isKindOfClass:MTLAccelerationStructureTriangleGeometryDescriptor.class]) {
                auto t=(MTLAccelerationStructureTriangleGeometryDescriptor *)g;
                const auto w=width(t.vertexFormat),align=w<=6?2u:4u;
                const NSUInteger stride=t.vertexStride?:w;
                if (!w || stride<w || stride%align || t.vertexBufferOffset%stride ||
                    (t.indexBuffer && t.indexType!=MTLIndexTypeUInt16 && t.indexType!=MTLIndexTypeUInt32) ||
                    t.transformationMatrixLayout>MTLMatrixLayoutRowMajor) return {};
                n=t.triangleCount;
            } else if ([g isKindOfClass:MTLAccelerationStructureBoundingBoxGeometryDescriptor.class]) {
                auto a=(MTLAccelerationStructureBoundingBoxGeometryDescriptor *)g;
                if (a.boundingBoxStride<24 || a.boundingBoxStride%4) return {};
                n=a.boundingBoxCount;
            } else return {};
            auto size=g.primitiveDataElementSize,stride=g.primitiveDataStride?:size;
            if (!n || n>limit-count || size%4 || size>stride || stride%4 || (g.primitiveDataBuffer && !size) ||
                g.primitiveDataBufferOffset%4 || size>(UINT32_MAX-payload)/n ||
                g.intersectionFunctionTableOffset>UINT32_MAX) return {};
            payload+=n*size;
            count+=n;
        }
    } else if ([desc isKindOfClass:MTLInstanceAccelerationStructureDescriptor.class]) {
        auto t=(MTLInstanceAccelerationStructureDescriptor *)desc;
        const size_t step=instanceSize(t.instanceDescriptorType);
        if (!step || (t.instanceDescriptorStride && t.instanceDescriptorStride<step) ||
            t.instanceDescriptorStride%4 || t.instanceDescriptorBufferOffset%64 ||
            t.instanceTransformationMatrixLayout>MTLMatrixLayoutRowMajor || t.motionTransformBuffer ||
            t.instanceCount>limit) return {};
        instances=count=t.instanceCount;
    } else return {};
    if (!count) return {};
    const auto size=total(instances,std::max<size_t>(2,count)*2-1)+payload;
    if (size>d.maxBufferLength) return {};
    return {size,size,desc.usage&MTLAccelerationStructureUsageRefit?size:0};
}

struct Build {
    driver::Session::Batch &batch;
    xMetalDevice *device;
    driver::Buffer *scratch,*dst;
    MTLAccelerationStructureDescriptor *original;
    NSSet *resident;
    MTLAccelerationStructureRefitOptions update;

    bool rows(id<MTLBuffer> buffer,NSUInteger offset,size_t count,size_t stride,size_t bytes,
              std::vector<uint8_t> &out,MTL4BufferRange range={},size_t align=4)
    {
        if (resident) {
            buffer=(id)resolve(resident,range,offset);
            if (!buffer || range.bufferAddress%align || !count || !stride || bytes>range.length ||
                count-1>(range.length-bytes)/stride) return false;
        }
        if (object_getClass(buffer)!=xMetalBuffer.class || buffer.device!=(id)device || buffer.isAliasable ||
            !count || !stride || offset>=buffer.length || bytes>buffer.length-offset ||
            count-1>(buffer.length-offset-bytes)/stride) return false;
        auto b=[(xMetalBuffer *)buffer backing];
        if (b==scratch || b==dst) return false;
        out.resize((count-1)*stride+bytes);
        return batch.readBuildInput(b,offset,out.data(),out.size());
    }
    bool header(xMetalAccelerationStructure *a,Header &h)
    {
        if (object_getClass(a)!=xMetalAccelerationStructure.class || a.device!=(id)device || a.isAliasable ||
            !batch.readBuildInput(a.backing,0,&h,sizeof(h))) return false;
        return h.self==a.backing->gpuAddress() && h.box.valid() && h.leaves && h.leaves<=0xffffff &&
               h.nodes>=h.leaves && h.nodes<=2*h.leaves-1 && (!h.instances || h.instances==h.leaves) &&
               h.root==h.self+rootOffset(h.instances,h.nodes) && h.compacted==total(h.instances,h.nodes)+h.payload &&
               h.payload%4==0 && (!h.instances || !h.payload) &&
               h.compacted<=h.size && h.size<=a.size;
    }
    bool triangles(MTLAccelerationStructureTriangleGeometryDescriptor *t,Builder &b,Leaf common,
                   MTL4AccelerationStructureTriangleGeometryDescriptor *ranges)
    {
        std::vector<uint8_t> triangles,vertices;
        const size_t w=width(t.vertexFormat),stride=t.vertexStride?:w;
        const size_t n=t.triangleCount*3,step=t.indexType==MTLIndexTypeUInt16?2:4;
        auto index=[&](size_t i) {
            if (triangles.empty()) return uint32_t(i);
            uint32_t v=0;
            std::memcpy(&v,triangles.data()+step*i,step);
            return v;
        };
        size_t count=n;
        if (t.indexBuffer || ranges.indexBuffer.bufferAddress) {
            if ((t.indexType!=MTLIndexTypeUInt16 && t.indexType!=MTLIndexTypeUInt32) || t.indexBufferOffset%step ||
                !rows(t.indexBuffer,t.indexBufferOffset,n,step,step,triangles,ranges.indexBuffer,step)) return false;
            count=0;
            for (size_t i=0;i<n;++i) count=std::max(count,size_t(index(i))+1);
        }
        if (!rows(t.vertexBuffer,t.vertexBufferOffset,count,stride,w,vertices,ranges.vertexBuffer,w<=6?2:4)) return false;
        Matrix m;
        if (t.transformationMatrixBuffer || ranges.transformationMatrixBuffer.bufferAddress) {
            std::vector<uint8_t> raw;
            if (t.transformationMatrixBufferOffset%4 ||
                !rows(t.transformationMatrixBuffer,t.transformationMatrixBufferOffset,1,48,48,raw,
                      ranges.transformationMatrixBuffer)) return false;
            float f[12];
            std::memcpy(f,raw.data(),48);
            if (!m.load(f,t.transformationMatrixLayout==MTLMatrixLayoutRowMajor)) return false;
        }
        for (uint32_t i=0;i<t.triangleCount;++i) {
            auto &item=b.primitives.emplace_back();
            item.leaf=common;
            item.leaf.id=i;
            for (unsigned j=0;j<3;++j) {
                Point p{};
                const auto *v=vertices.data()+stride*index(i*3+j);
                if (w>=8) std::memcpy(p.v,v,w);
                else {
                    _Float16 h[3]{};
                    std::memcpy(h,v,w);
                    for (unsigned k=0;k<3;++k) p.v[k]=float(h[k]);
                }
                p=m.apply(p);
                for (float x:p.v) if (!std::isfinite(x)) return false;
                item.leaf.p[j]=p;
                item.box.add(p);
            }
        }
        return true;
    }
    bool geometry(MTLPrimitiveAccelerationStructureDescriptor *p,Header &h,Builder &b)
    {
        h.flags=4|8|64;
        for (MTLAccelerationStructureGeometryDescriptor *g in p.geometryDescriptors) {
            Leaf common;
            common.geometry=h.geometryCount++;
            id ranges=resident?((MTL4PrimitiveAccelerationStructureDescriptor *)original).geometryDescriptors[common.geometry]:nil;
            common.table=uint32_t(g.intersectionFunctionTableOffset);
            common.options=g.allowDuplicateIntersectionFunctionInvocation;
            h.flags&=g.opaque?~8u:~4u;
            if (!g.opaque) common.type|=Transparent;
            const size_t first=b.primitives.size();
            const bool tri=[g isKindOfClass:MTLAccelerationStructureTriangleGeometryDescriptor.class];
            if (!tri) ++h.boxGeometries;
            if (!(update&MTLAccelerationStructureRefitOptionVertexData)) {
                const auto n=tri?((MTLAccelerationStructureTriangleGeometryDescriptor *)g).triangleCount:
                    ((MTLAccelerationStructureBoundingBoxGeometryDescriptor *)g).boundingBoxCount;
                if (tri) h.flags&=~64u;
                else common.type|=Bounds;
                for (uint32_t i=0;i<n;++i) {
                    auto &item=b.primitives.emplace_back();
                    item.leaf=common;
                    item.leaf.id=i;
                }
            } else if (tri) {
                h.flags&=~64u;
                if (!triangles((MTLAccelerationStructureTriangleGeometryDescriptor *)g,b,common,ranges)) return false;
            } else {
                auto a=(MTLAccelerationStructureBoundingBoxGeometryDescriptor *)g;
                auto r=(MTL4AccelerationStructureBoundingBoxGeometryDescriptor *)ranges;
                std::vector<uint8_t> raw;
                if (a.boundingBoxBufferOffset%4 ||
                    !rows(a.boundingBoxBuffer,a.boundingBoxBufferOffset,a.boundingBoxCount,a.boundingBoxStride,24,raw,
                          r.boundingBoxBuffer))
                    return false;
                for (uint32_t i=0;i<a.boundingBoxCount;++i) {
                    auto &item=b.primitives.emplace_back();
                    std::memcpy(&item.box,raw.data()+i*a.boundingBoxStride,sizeof(Box));
                    if (!item.box.valid()) return false;
                    item.leaf=common;
                    item.leaf.id=i;
                    item.leaf.type|=Bounds;
                    item.leaf.p[0]=item.box.lo;
                    item.leaf.p[1]=item.box.hi;
                }
            }
            if (auto size=g.primitiveDataElementSize) {
                const auto start=b.payload.size(),n=b.primitives.size()-first;
                const auto stride=g.primitiveDataStride?:size;
                std::vector<uint8_t> raw;
                auto r=(MTL4AccelerationStructureGeometryDescriptor *)ranges;
                if ((update&MTLAccelerationStructureRefitOptionPerPrimitiveData) &&
                    !rows(g.primitiveDataBuffer,g.primitiveDataBufferOffset,n,stride,size,raw,r.primitiveDataBuffer))
                    return false;
                b.payload.resize(start+n*size);
                for (size_t i=0;i<n;++i) {
                    auto &leaf=b.primitives[first+i].leaf;
                    leaf.primitiveOffset=uint32_t(start+i*size);
                    leaf.primitiveSize=uint32_t(size);
                    if (!raw.empty()) std::memcpy(b.payload.data()+leaf.primitiveOffset,raw.data()+i*stride,size);
                }
            }
        }
        return true;
    }
    bool instances(MTLInstanceAccelerationStructureDescriptor *t,Builder &b)
    {
        const bool indirect=t.instanceDescriptorType==MTLAccelerationStructureInstanceDescriptorTypeIndirect;
        const size_t step=instanceSize(t.instanceDescriptorType),stride=t.instanceDescriptorStride?:step;
        MTL4BufferRange descriptors;
        uint32_t count=uint32_t(t.instanceCount);
        std::vector<uint8_t> raw;
        if ([original isKindOfClass:MTL4InstanceAccelerationStructureDescriptor.class]) {
            descriptors=((MTL4InstanceAccelerationStructureDescriptor *)original).instanceDescriptorBuffer;
        } else if ([original isKindOfClass:MTL4IndirectInstanceAccelerationStructureDescriptor.class]) {
            auto d=(MTL4IndirectInstanceAccelerationStructureDescriptor *)original;
            descriptors=d.instanceDescriptorBuffer;
            if (!rows(nil,0,1,4,4,raw,d.instanceCountBuffer)) return false;
            std::memcpy(&count,raw.data(),4);
        } else if ([original isKindOfClass:MTLIndirectInstanceAccelerationStructureDescriptor.class]) {
            auto d=(MTLIndirectInstanceAccelerationStructureDescriptor *)original;
            if (!rows(d.instanceCountBuffer,d.instanceCountBufferOffset,1,4,4,raw)) return false;
            std::memcpy(&count,raw.data(),4);
        }
        if (!count || count>t.instanceCount || !rows(t.instanceDescriptorBuffer,t.instanceDescriptorBufferOffset,
            count,stride,step,raw,descriptors)) return false;
        struct Child { Header h; uint64_t token=0; };
        std::map<uint64_t,Child> cache;
        for (uint32_t i=0;i<count;++i) {
            MTLAccelerationStructureUserIDInstanceDescriptor src{};
            uint64_t index;
            if (indirect) {
                MTLIndirectAccelerationStructureInstanceDescriptor ref;
                std::memcpy(&ref,raw.data()+i*stride,sizeof(ref));
                src.transformationMatrix=ref.transformationMatrix;
                src.options=ref.options;
                src.mask=ref.mask;
                src.intersectionFunctionTableOffset=ref.intersectionFunctionTableOffset;
                src.userID=ref.userID;
                index=ref.accelerationStructureID._impl;
            } else {
                std::memcpy(&src,raw.data()+i*stride,step);
                index=src.accelerationStructureIndex;
                if (index>=t.instancedAccelerationStructures.count) return false;
            }
            if (src.options&~15u || (src.options&12)==12 || src.mask>255 ||
                src.intersectionFunctionTableOffset>=1u<<24) return false;
            auto [it,fresh]=cache.try_emplace(index);
            auto &h=it->second.h;
            if (fresh) {
                xMetalAccelerationStructure *child=indirect?xMetalResolveResourceID(device,{index}):
                                                          (id)t.instancedAccelerationStructures[index];
                if (!header(child,h) || h.instances || child.backing==dst ||
                    (resident && ![resident containsObject:child] && !(child.heap && [resident containsObject:child.heap])))
                    return false;
                it->second.token=child.gpuResourceID._impl;
                if (!it->second.token) return false;
            }
            auto &record=b.instances.emplace_back();
            float f[12];
            std::memcpy(f,&src.transformationMatrix,sizeof(f));
            if (!record.transform.load(f,t.instanceTransformationMatrixLayout==MTLMatrixLayoutRowMajor) ||
                !record.transform.inverse(record.inverse)) return false;
            record.root=h.root;
            record.childID=it->second.token;
            record.offset=uint32_t(h.root-h.self);
            record.offsetFlags=src.intersectionFunctionTableOffset|(uint32_t(src.options)<<24);
            record.user=src.userID;
            auto &item=b.primitives.emplace_back();
            for (unsigned k=0;k<8;++k) {
                Point p{};
                for (unsigned j=0;j<3;++j) p.v[j]=((k>>j)&1?h.box.hi:h.box.lo).v[j];
                item.box.add(record.transform.apply(p));
            }
            item.leaf.id=i;
            item.leaf.type|=Top;
            item.leaf.p[0]=item.box.lo;
            item.leaf.p[1]=item.box.hi;
            const uint32_t flags=src.options&12 ? (h.flags&~12u)|(src.options&12) : h.flags;
            const uint32_t mask=(src.mask<<8)|flags;
            std::memcpy(item.leaf.p[2].v,&mask,4);
        }
        return true;
    }
    bool refit(xMetalAccelerationStructure *src,const Header &old,Builder &b)
    {
        if (!(old.usage&MTLAccelerationStructureUsageRefit) || old.leaves!=b.primitives.size() || old.payload!=b.payload.size() ||
            old.instances!=b.instances.size()) return false;
        if (old.payload && !(update&MTLAccelerationStructureRefitOptionPerPrimitiveData) &&
            !batch.readBuildInput(src.backing,old.compacted-old.payload,b.payload.data(),old.payload)) return false;
        std::vector<Leaf> prior(old.nodes);
        if (!batch.readBuildInput(src.backing,old.root-old.self,prior.data(),prior.size()*64)) return false;
        std::vector<size_t> first;
        for (size_t i=0;i<b.primitives.size();++i)
            if (!b.primitives[i].leaf.id) first.push_back(i);
        std::vector<Primitive> ordered;
        ordered.reserve(old.leaves);
        auto collect=[&](auto &self,uint32_t index,unsigned depth)->bool {
            if (depth>16 || index>=prior.size()) return false;
            const auto &leaf=prior[index];
            if (!(leaf.type&Terminal)) {
                Inner node;
                std::memcpy(&node,&leaf,64);
                if (node.count<2 || node.count>8 || node.first<=index || node.count>old.nodes ||
                    node.first>old.nodes-node.count) return false;
                for (unsigned i=0;i<node.count;++i) if (!self(self,node.first+i,depth+1)) return false;
                return true;
            }
            if (leaf.geometry>=first.size() || ordered.size()>=b.primitives.size()) return false;
            const auto i=first[leaf.geometry]+leaf.id;
            if (i>=b.primitives.size()) return false;
            auto &item=b.primitives[i];
            if (item.leaf.type!=leaf.type || item.leaf.id!=leaf.id || item.leaf.geometry!=leaf.geometry ||
                item.leaf.table!=leaf.table || item.leaf.primitiveSize!=leaf.primitiveSize ||
                item.leaf.primitiveOffset!=leaf.primitiveOffset || item.leaf.options!=leaf.options) return false;
            if (!(update&MTLAccelerationStructureRefitOptionVertexData)) {
                if (old.instances) return false;
                item.leaf=leaf;
                item.box.add(leaf.p[0]);
                item.box.add(leaf.p[1]);
                if (!(leaf.type&Bounds)) item.box.add(leaf.p[2]);
            }
            ordered.push_back(item);
            return true;
        };
        if (!collect(collect,0,0) || ordered.size()!=old.leaves) return false;
        b.primitives=std::move(ordered);
        b.refit=true;
        return true;
    }
};
}
