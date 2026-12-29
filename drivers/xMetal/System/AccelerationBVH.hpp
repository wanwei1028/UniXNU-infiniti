// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <algorithm>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <vector>

namespace xmetal::bvh {
struct Point { float v[3]{}; };
struct Box {
    Point lo{{INFINITY,INFINITY,INFINITY}},hi{{-INFINITY,-INFINITY,-INFINITY}};
    bool valid() const {
        for (unsigned j=0;j<3;++j)
            if (!std::isfinite(lo.v[j]) || !std::isfinite(hi.v[j]) || lo.v[j]>hi.v[j]) return false;
        return true;
    }
    void add(Point p) {
        for (unsigned j=0;j<3;++j) {
            lo.v[j]=std::min(lo.v[j],p.v[j]);
            hi.v[j]=std::max(hi.v[j],p.v[j]);
        }
    }
};
struct Matrix {
    float m[3][4]={{1,0,0,0},{0,1,0,0},{0,0,1,0}};
    bool load(const float *p,bool rows) {
        for (unsigned i=0;i<3;++i) for (unsigned j=0;j<4;++j) {
            m[i][j]=p[rows?4*i+j:3*j+i];
            if (!std::isfinite(m[i][j])) return false;
        }
        return true;
    }
    Point apply(Point p) const {
        Point q;
        for (unsigned i=0;i<3;++i)
            q.v[i]=m[i][0]*p.v[0]+m[i][1]*p.v[1]+m[i][2]*p.v[2]+m[i][3];
        return q;
    }
    bool inverse(Matrix &out) const {
        double cof[3][3]{};
        for (int i=0;i<3;++i) for (int j=0;j<3;++j) {
            const auto *a=m[(i+1)%3],*b=m[(i+2)%3];
            cof[i][j]=double(a[(j+1)%3])*b[(j+2)%3]-double(a[(j+2)%3])*b[(j+1)%3];
        }
        const auto det=m[0][0]*cof[0][0]+m[0][1]*cof[0][1]+m[0][2]*cof[0][2];
        if (!det || !std::isfinite(det)) return false;
        for (unsigned i=0;i<3;++i) {
            auto &row=out.m[i];
            row[3]=0;
            for (unsigned j=0;j<3;++j) {
                row[j]=float(cof[j][i]/det);
                row[3]-=row[j]*m[j][3];
                if (!std::isfinite(row[j]) || !std::isfinite(row[3])) return false;
            }
        }
        return true;
    }
};

// A8xx non-bindless traversal addresses 64-byte nodes relative to root.
// Each node's parent lives at root - 4*(nodeIndex+1).
enum : uint32_t { Top=1u<<24, Terminal=2u<<24, Transparent=4u<<24, Bounds=8u<<24 };
struct Header {
    Box box;
    uint64_t root=0;
    uint32_t flags=0,dispatch[3]{};
    uint64_t compacted=0,serial=0,size=0,instances=0,self=0;
    uint32_t nodes=0,leaves=0,usage=0,geometryCount=0,payload=0,boxGeometries=0,reserved[4]{};
};
struct Instance {
    uint64_t root=0;
    uint32_t user=0,offsetFlags=0;
    Matrix inverse;
    uint32_t offset=0,reserved=0;
    uint64_t childID=0;
    Matrix transform;
};
struct Leaf {
    uint32_t id=0;
    Point p[3]{};
    uint32_t geometry=0,table=0,primitiveOffset=0,primitiveSize=0,options=0,type=Terminal;
};
struct Inner {
    uint32_t first=0;
    uint16_t base[3]{};
    uint8_t extent[8][2][3]{},exponent[3]{},count=0;
    uint16_t type=0;
};
static_assert(sizeof(Header)==128 && sizeof(Instance)==128 && sizeof(Leaf)==64 && sizeof(Inner)==64);
inline size_t rootOffset(size_t instances,size_t n)
{
    return (sizeof(Header)+instances*sizeof(Instance)+4*n+63)&~size_t(63);
}
inline size_t total(size_t instances,size_t n) { return rootOffset(instances,n)+64*n; }
struct Primitive { Box box; Leaf leaf; };
struct Builder {
    std::vector<Primitive> primitives;
    std::vector<Instance> instances;
    std::vector<uint8_t> payload;
    std::vector<Leaf> nodes;
    std::vector<uint32_t> parents;
    bool refit=false;
    bool emit(uint32_t index,size_t first,size_t length,Box &box)
    {
        auto start=primitives.begin()+first;
        if (length==1) {
            box=start->box;
            nodes[index]=start->leaf;
            return box.valid();
        }
        for (auto it=start;it!=start+length;++it) {
            box.add(it->box.lo);
            box.add(it->box.hi);
        }
        if (!box.valid()) return false;
        if (!refit && length>8) {
            unsigned axis=0;
            for (unsigned i=1;i<3;++i)
                if (box.hi.v[i]-box.lo.v[i]>box.hi.v[axis]-box.lo.v[axis]) axis=i;
            std::sort(start,start+length,[axis](const auto &a,const auto &b) {
                return double(a.box.lo.v[axis])+a.box.hi.v[axis]<double(b.box.lo.v[axis])+b.box.hi.v[axis];
            });
        }
        Inner row;
        row.count=uint8_t(std::min<size_t>(length,8));
        row.first=uint32_t(nodes.size());
        row.type=instances.empty()?0:Top>>16;
        nodes.resize(nodes.size()+row.count);
        parents.resize(nodes.size(),index);
        Box child[8];
        for (unsigned i=0;i<row.count;++i) {
            const size_t begin=length*i/row.count,end=length*(i+1)/row.count;
            if (!emit(row.first+i,first+begin,end-begin,child[i])) return false;
        }
        for (unsigned j=0;j<3;++j) {
            uint32_t bits;
            std::memcpy(&bits,&box.lo.v[j],4);
            row.base[j]=uint16_t((bits+((bits>>31)?65535u:0u))>>16);
            bits=uint32_t(row.base[j])<<16;
            float base;
            std::memcpy(&base,&bits,4);
            const auto span=double(box.hi.v[j])-base;
            if (!std::isfinite(span)) return false;
            // The high endpoint rounds outward, so its scaled value must be strictly below 255.
            const int exp=span>0 ? std::max(-133,std::ilogb(span/255.0)+1) : -133;
            if (exp>120) return false;
            row.exponent[j]=uint8_t(exp+134);
            for (unsigned k=0;k<8;++k) {
                if (k>=row.count) { row.extent[k][0][j]=255; continue; }
                const auto lo=std::ldexp(double(child[k].lo.v[j])-base,-exp);
                const auto hi=std::ldexp(double(child[k].hi.v[j])-base,-exp);
                const auto low=lo>0?std::floor(std::nextafter(lo,0.0)):0;
                const auto high=hi>0?std::ceil(std::nextafter(hi,INFINITY)):0;
                if (low<0 || high>255 || low>high) return false;
                row.extent[k][0][j]=uint8_t(low);
                row.extent[k][1][j]=uint8_t(high);
            }
        }
        std::memcpy(&nodes[index],&row,64);
        return true;
    }
    bool encode(Header &h,std::vector<uint8_t> &bytes)
    {
        nodes.resize(1);
        parents.push_back(UINT32_MAX);
        if (primitives.empty() || !emit(0,0,primitives.size(),h.box)) return false;
        h.nodes=uint32_t(nodes.size());
        h.instances=instances.size();
        h.leaves=uint32_t(primitives.size());
        const auto off=rootOffset(h.instances,h.nodes);
        h.root=h.self+off;
        h.payload=uint32_t(payload.size());
        h.compacted=total(h.instances,h.nodes)+h.payload;
        h.dispatch[0]=uint32_t((h.compacted+1023)/1024);
        h.dispatch[1]=h.dispatch[2]=1;
        if (h.compacted>h.size) return false;
        bytes.resize(h.compacted);
        std::memcpy(bytes.data(),&h,sizeof(h));
        if (h.instances) std::memcpy(bytes.data()+sizeof(h),instances.data(),instances.size()*sizeof(Instance));
        for (size_t i=0;i<nodes.size();++i)
            std::memcpy(bytes.data()+off-4*(i+1),&parents[i],4);
        std::memcpy(bytes.data()+off,nodes.data(),nodes.size()*64);
        if (h.payload) std::memcpy(bytes.data()+h.compacted-h.payload,payload.data(),h.payload);
        return true;
    }
};
}
