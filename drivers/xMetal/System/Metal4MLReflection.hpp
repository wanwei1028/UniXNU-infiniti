// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <new>
#include <string>
#include <utility>
#include <vector>

namespace xmetal::ml {
struct Tensor {
    std::string name;
    std::vector<uint32_t> shape;
    uint32_t bits=0;
};
struct Reflection {
    std::string name;
    std::vector<Tensor> inputs,outputs;
};

namespace reflection {
// Static, single-function MPSGraph reflection.fb produced by metal-package-builder.
// FlatBuffer references point forward from each offset word. A table's signed
// displacement to its vtable can point either way when tables share a layout.
class Reader {
    const uint8_t *data;
    size_t size;
    struct Span { size_t start,end; bool layout; };
    std::vector<Span> spans;

    uint16_t u16(size_t p) const { return data[p] | uint16_t(data[p+1])<<8; }
    uint32_t u32(size_t p) const { return u16(p) | uint32_t(u16(p+2))<<16; }
    bool span(size_t p,size_t length,bool layout=false)
    {
        if (p>size || length>size-p) return false;
        spans.push_back({p,p+length,layout});
        return true;
    }
    bool complete()
    {
        std::sort(spans.begin(),spans.end(),[](auto a,auto b){return a.start<b.start;});
        Span previous{};
        for (auto s:spans) {
            if (s.layout && previous.layout && s.start==previous.start && s.end==previous.end) continue;
            if (s.start<previous.end || s.start-previous.end>3) return false;
            for (auto i=previous.end;i<s.start;++i) if (data[i]) return false;
            previous=s;
        }
        if (size-previous.end>3) return false;
        for (auto i=previous.end;i<size;++i) if (data[i]) return false;
        return true;
    }
    // The caller has already checked the containing table or vector.
    bool target(size_t field,size_t &p) const
    {
        const auto delta=u32(field);
        if (!delta || delta%4 || delta>size-field-4) return false;
        p=field+delta;
        return true;
    }
    template<size_t N>
    bool table(size_t field,size_t (&fields)[N])
    {
        size_t p;
        if (!target(field,p) || !span(p,4+4*N)) return false;
        const auto raw=u32(p);
        const int64_t delta=raw<=INT32_MAX ? int64_t(raw) : int64_t(raw)-(INT64_C(1)<<32);
        const int64_t v=int64_t(p)-delta;
        if (v<0 || v%2 || !span(size_t(v),4+2*N,true) || u16(v)!=4+2*N || u16(v+2)!=4+4*N)
            return false;
        unsigned seen=0;
        for (size_t i=0;i<N;++i) {
            const auto offset=u16(v+4+2*i);
            if (!offset || offset%4 || offset>4*N || (seen&(1u<<(offset/4)))) return false;
            seen|=1u<<(offset/4);
            fields[i]=p+offset;
        }
        return true;
    }
    bool vector(size_t field,size_t limit,size_t &first,size_t &count)
    {
        size_t p;
        if (!target(field,p)) return false;
        count=u32(p);
        first=p+4;
        return count<=limit && span(p,4+4*count);
    }
    bool name(size_t field,std::string &result)
    {
        size_t p;
        if (!target(field,p)) return false;
        const size_t n=u32(p);
        if (!n || n>size || !span(p,5+n) || data[p+4+n]) return false;
        const uint8_t *s=data+p+4;
        // Names cross a UTF-8 API boundary. Disallow embedded NULs, overlong
        // encodings, surrogate code points and out-of-range scalars.
        for (size_t i=0;i<n;) {
            const auto lead=s[i++];
            if (!lead) return false;
            if (lead<0x80) continue;
            if (lead<0xc2 || lead>0xf4) return false;
            auto extra=lead<0xe0 ? 1u : lead<0xf0 ? 2u : 3u;
            if (extra>n-i || (lead==0xe0 && s[i]<0xa0) || (lead==0xed && s[i]>=0xa0) ||
                (lead==0xf0 && s[i]<0x90) || (lead==0xf4 && s[i]>=0x90)) return false;
            while (extra--) if ((s[i++]&0xc0)!=0x80) return false;
        }
        result.assign(reinterpret_cast<const char *>(s),n);
        return true;
    }
    bool tensor(size_t field,Tensor &t)
    {
        size_t f[5],dims,rank,aux,count;
        if (!table(field,f) || !name(f[0],t.name) || !vector(f[1],8,dims,rank) ||
            !rank || rank!=u32(f[3]) || !vector(f[2],0,aux,count)) return false;
        const auto type=u32(f[4]); // MPSDataTypeFloatBit | bit width
        if (type!=0x10000010 && type!=0x10000020) return false;
        t.bits=type&0xff;
        size_t bytes=t.bits/8;
        for (size_t i=0;i<rank;++i) {
            const auto d=u32(dims+4*i);
            if (!d || d>INT32_MAX || d>SIZE_MAX/bytes) return false;
            bytes*=d;
            t.shape.push_back(d);
        }
        return true;
    }
public:
    Reader(const uint8_t *p,size_t n):data(p),size(n) {}
    bool read(Reflection &out)
    {
        size_t root[3],fn[3],functions,number;
        std::string format;
        if (!data || size%4 || size>1048576 || !span(0,4) || !table(0,root) || u32(root[0])!=1 ||
            !name(root[1],format) || format!="mpsgraph" || !vector(root[2],1,functions,number) ||
            number!=1 || !table(functions,fn) || !name(fn[0],out.name)) return false;
        for (size_t kind=1;kind<=2;++kind) {
            size_t first,count;
            if (!vector(fn[kind],31-out.inputs.size(),first,count) || !count) return false;
            for (size_t i=0;i<count;++i) {
                Tensor t;
                if (!tensor(first+4*i,t)) return false;
                for (auto &list:{&out.inputs,&out.outputs})
                    for (auto &prior:*list) if (prior.name==t.name) return false;
                (kind==1 ? out.inputs : out.outputs).push_back(std::move(t));
            }
        }
        return complete();
    }
};
} // namespace reflection

inline bool reflect(const uint8_t *data,size_t bytes,Reflection &out)
{
    try {
        Reflection parsed;
        if (!reflection::Reader(data,bytes).read(parsed)) return false;
        out=std::move(parsed);
        return true;
    } catch (const std::bad_alloc &) { return false; }
}
} // namespace xmetal::ml
