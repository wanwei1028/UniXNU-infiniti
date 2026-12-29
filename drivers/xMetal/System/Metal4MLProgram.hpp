// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "Metal4MLReflection.hpp"
#include <algorithm>
#include <cmath>
#include <cstring>
#include <string_view>

// MLIR v6, MPS 1.3.4 as emitted by metal-package-builder. Keep this reader
// deliberately closed: no resources, dialect callbacks, symbol resolution,
// textual fallback, external files, dynamic extents or executable blobs.
// https://mlir.llvm.org/docs/BytecodeFormat/
namespace xmetal::ml {
// Shared parameter layout with learning.metal. A zero rank selects
// flat indexing. A nonzero rank walks axes from innermost to outermost.
struct Parameters {
    uint32_t count=0,left=0,right=0,operation=0;
    uint32_t rows=0,columns=0,inner=0,flags=0;
    uint32_t axes[8]{};
};
static_assert(sizeof(Parameters)==64);

struct Value {
    enum Op : uint32_t {
        Input, Constant, Add, Multiply, Subtract, Relu, Matmul,
        Divide, Maximum, Minimum, Absolute, Square, SquareRoot, Floor, Ceil, Round, Sign,
        Exponent, Logarithm, ReduceSum, ReduceMean, ReduceMin, ReduceMax, ReduceProduct,
        Tanh, Sigmoid, ReciprocalSquareRoot, Reciprocal,
        Softmax, Gelu, LayerNorm, Transpose, Reshape, Concat, Slice, Pad,
        Conv2D, MaxPool2D, AvgPool2D
    } op=Input;
    Parameters params{};
    std::vector<uint32_t> dims;
    uint32_t bits=0,elements=0,x=0,y=0;
    bool transposeX=false,transposeY=false,axisConstant=false;
    std::vector<uint8_t> data;
    uint32_t bytes() const {return elements*(bits/8);}
};
struct Program {
    Reflection signature;
    std::vector<Value> values;
    std::vector<unsigned> outputs;
};
namespace graph {
inline bool elementwise(const Value &a,const Value &b,Value &out)
{
    const auto rank=std::max(a.dims.size(),b.dims.size());
    if (!rank || rank>8 || rank!=out.dims.size()) return false;
    // An omitted leading dimension contributes one. Every output axis
    // must be the exact joint extent, including axes that stay singleton.
    bool flat=true;
    auto &p=out.params;
    p.rows=uint32_t(rank);
    p.flags=0;
    for (size_t k=0;k<rank;++k) {
        const auto x=k<a.dims.size() ? a.dims[a.dims.size()-1-k] : 1u;
        const auto y=k<b.dims.size() ? b.dims[b.dims.size()-1-k] : 1u;
        const auto d=out.dims[rank-1-k];
        if (!x || !y || (x!=y && x!=1 && y!=1) || d!=std::max(x,y)) return false;
        if (x!=1) p.flags|=1u<<k;
        if (y!=1) p.flags|=1u<<(8+k);
        p.axes[k]=d;
        if ((k<a.dims.size() && x!=d) || (k<b.dims.size() && y!=d)) flat=false;
    }
    if (flat) p.rows=0;
    return true;
}

// Reduction axes are compile-time one-dimensional i32 constants. Keep
// the public tensor ABI floating point and retain every reduced dimension.
inline bool reduction(const Value &input,const Value &axes,Value &out)
{
    const auto rank=unsigned(input.dims.size());
    if (!rank || rank>8 || out.dims.size()!=rank || axes.op!=Value::Constant || !axes.axisConstant ||
        axes.bits!=32 || axes.dims.size()!=1 || axes.dims[0]!=axes.elements || !axes.elements ||
        axes.elements>rank || axes.data.size()!=4u*axes.elements || input.axisConstant ||
        input.bits!=out.bits || (input.bits!=16 && input.bits!=32)) return false;
    uint32_t mask=0;
    for (unsigned i=0;i<axes.elements;++i) {
        int32_t axis=0;
        std::memcpy(&axis,axes.data.data()+4*i,4);
        if (axis<0) axis+=int32_t(rank);
        if (axis<0 || unsigned(axis)>=rank) return false;
        const uint32_t bit=1u<<(rank-1-unsigned(axis));
        if (mask&bit) return false;
        mask|=bit;
    }
    auto &p=out.params;
    p.rows=rank;
    p.flags=mask;
    p.inner=1;
    // A single run of reduced axes is one strided interval. Record
    // the product of trailing non-reduced extents as its memory step.
    p.columns=0;
    const auto first=unsigned(__builtin_ctz(mask));
    const auto run=mask>>first;
    uint32_t count=1;
    for (unsigned k=0;k<rank;++k) {
        const auto extent=input.dims[rank-1-k];
        const bool reduced=mask&(1u<<k);
        if (!extent || extent>(1u<<24)/count || out.dims[rank-1-k]!=(reduced ? 1u : extent)) return false;
        if (k==first && !(run&(run+1))) p.columns=count;
        count*=extent;
        p.axes[k]=extent;
        if (reduced) p.inner*=extent;
    }
    if (count!=input.elements || count/p.inner!=out.elements) return false;
    // The four-slot shader ABI reserves a second input even for unary
    // operators. Axis metadata is consumed here, never bound as FP data.
    out.y=out.x;
    p.right=input.elements;
    return true;
}

inline bool floatTensor(const Value &v)
{
    if (v.axisConstant || (v.bits!=16 && v.bits!=32) || v.dims.empty() || v.dims.size()>8) return false;
    uint32_t count=1;
    for (auto d:v.dims) {
        if (!d || d>(1u<<24)/count) return false;
        count*=d;
    }
    return v.elements==count;
}

inline bool normalizeAxis(int32_t axis,size_t rank,unsigned &out)
{
    if (axis<0) axis+=int32_t(rank);
    if (axis<0 || size_t(axis)>=rank) return false;
    out=unsigned(axis);
    return true;
}

inline uint32_t floatBits(float value)
{
    uint32_t bits=0;
    std::memcpy(&bits,&value,sizeof(bits));
    return bits;
}

inline bool matmul(const Value &a,const Value &b,bool transposeX,bool transposeY,Value &out)
{
    if (!floatTensor(a) || !floatTensor(b) || !floatTensor(out) || a.bits!=b.bits || a.bits!=out.bits)
        return false;
    const auto ra=a.dims.size(),rb=b.dims.size(),ro=out.dims.size();
    const auto rank=std::max(ra,rb);
    if (ra<2 || ra>4 || rb<2 || rb>4 || ro!=rank) return false;
    const auto m=a.dims[ra-(transposeX?1:2)];
    const auto kA=a.dims[ra-(transposeX?2:1)];
    const auto kB=b.dims[rb-(transposeY?1:2)];
    const auto n=b.dims[rb-(transposeY?2:1)];
    if (kA!=kB || out.dims[ro-2]!=m || out.dims[ro-1]!=n || uint64_t(out.elements)*kA>(1ull<<30))
        return false;
    auto &p=out.params;
    p={out.elements,a.elements,b.elements,uint32_t(Value::Matmul),m,n,kA,
       unsigned(transposeX)|(unsigned(transposeY)<<1)};
    if (rank>2) {
        const auto batchRank=unsigned(rank-2);
        uint32_t batchCount=1;
        for (unsigned i=0;i<batchRank;++i) {
            const auto dA=i<ra-2 ? a.dims[ra-3-i] : 1u;
            const auto dB=i<rb-2 ? b.dims[rb-3-i] : 1u;
            const auto dO=out.dims[ro-3-i];
            if ((dA!=dB && dA!=1 && dB!=1) || dO!=std::max(dA,dB)) return false;
            if (dA!=1) p.flags|=1u<<(8u+i);
            if (dB!=1) p.flags|=1u<<(12u+i);
            p.axes[2+i]=dO;
            batchCount*=dO;
        }
        p.axes[0]=batchCount;
        p.axes[1]=batchRank;
    }
    return true;
}

inline bool softmax(const Value &x,int32_t axis,Value &out)
{
    unsigned norm=0;
    if (!floatTensor(x) || !floatTensor(out) || x.bits!=out.bits || x.dims!=out.dims ||
        !normalizeAxis(axis,x.dims.size(),norm)) return false;
    uint32_t inner=1;
    for (size_t i=norm+1;i<x.dims.size();++i) inner*=x.dims[i];
    out.params={out.elements,x.elements,x.elements,uint32_t(Value::Softmax),x.dims[norm],inner,0,0};
    out.y=out.x;
    return true;
}

inline bool gelu(const Value &x,bool approximate,Value &out)
{
    if (!floatTensor(x) || !floatTensor(out) || x.bits!=out.bits || x.dims!=out.dims) return false;
    out.params={out.elements,x.elements,x.elements,uint32_t(Value::Gelu),0,0,0,approximate?1u:0u};
    out.y=out.x;
    return true;
}

inline bool layerNorm(const Value &x,int32_t firstAxis,int32_t lastAxis,float epsilon,Value &out)
{
    unsigned first=0,last=0;
    if (!floatTensor(x) || !floatTensor(out) || x.bits!=out.bits || x.dims!=out.dims ||
        !normalizeAxis(firstAxis,x.dims.size(),first) || !normalizeAxis(lastAxis,x.dims.size(),last) ||
        first>last || !(epsilon>=0.f) || !std::isfinite(epsilon)) return false;
    uint32_t normLen=1,inner=1;
    for (unsigned i=first;i<=last;++i) normLen*=x.dims[i];
    for (size_t i=last+1;i<x.dims.size();++i) inner*=x.dims[i];
    out.params={out.elements,x.elements,x.elements,uint32_t(Value::LayerNorm),normLen,inner,0,0};
    out.params.axes[0]=floatBits(epsilon);
    out.y=out.x;
    return true;
}

inline bool transpose(const Value &x,const std::vector<uint32_t> &perm,Value &out)
{
    if (!floatTensor(x) || !floatTensor(out) || x.bits!=out.bits ||
        perm.size()!=x.dims.size() || out.dims.size()!=x.dims.size()) return false;
    const auto rank=x.dims.size();
    unsigned seen=0;
    uint32_t packedPerm=0;
    for (size_t k=0;k<rank;++k) {
        const auto pk=perm[k];
        if (pk>=rank || (seen&(1u<<pk)) || out.dims[k]!=x.dims[pk]) return false;
        seen|=1u<<pk;
        packedPerm|=pk<<(4u*unsigned(k));
    }
    auto &p=out.params;
    p={out.elements,x.elements,x.elements,uint32_t(Value::Transpose),uint32_t(rank),0,0,packedPerm};
    for (size_t k=0;k<rank;++k) p.axes[k]=x.dims[k];
    out.y=out.x;
    return true;
}

inline bool reshape(const Value &x,Value &out)
{
    if (!floatTensor(x) || !floatTensor(out) || x.bits!=out.bits || x.elements!=out.elements) return false;
    out.params={out.elements,x.elements,x.elements,uint32_t(Value::Reshape),0,0,0,0};
    out.y=out.x;
    return true;
}

inline bool concat(const Value &a,const Value &b,int32_t axis,Value &out)
{
    unsigned dim=0;
    if (!floatTensor(a) || !floatTensor(b) || !floatTensor(out) ||
        a.bits!=b.bits || a.bits!=out.bits ||
        a.dims.size()!=b.dims.size() || a.dims.size()!=out.dims.size() ||
        !normalizeAxis(axis,a.dims.size(),dim)) return false;
    for (size_t k=0;k<a.dims.size();++k) {
        if (k==dim) {
            if (uint64_t(a.dims[k])+b.dims[k]!=out.dims[k]) return false;
        } else if (a.dims[k]!=b.dims[k] || a.dims[k]!=out.dims[k]) return false;
    }
    uint32_t inner=1;
    for (size_t k=dim+1;k<a.dims.size();++k) inner*=a.dims[k];
    out.params={out.elements,a.elements,b.elements,uint32_t(Value::Concat),a.dims[dim],b.dims[dim],inner,0};
    return true;
}

inline bool slice(const Value &x,const std::vector<int32_t> &starts,const std::vector<uint32_t> &sizes,Value &out)
{
    if (!floatTensor(x) || !floatTensor(out) || x.bits!=out.bits) return false;
    const auto rank=x.dims.size();
    if (out.dims.size()!=rank || starts.size()!=rank || sizes.size()!=rank) return false;
    for (size_t k=0;k<rank;++k) {
        if (starts[k]<0 || !sizes[k] || sizes[k]!=out.dims[k] ||
            uint64_t(uint32_t(starts[k]))+sizes[k]>x.dims[k]) return false;
    }
    auto &p=out.params;
    p={out.elements,x.elements,x.elements,uint32_t(Value::Slice),uint32_t(rank),0,0,0};
    if (rank==1) {
        p.flags=1u;
        p.axes[0]=uint32_t(starts[0]);
    } else if (rank<=4) {
        for (size_t k=0;k<rank;++k) {
            if (uint32_t(starts[k])>0xffffu || out.dims[k]>0xffffu) return false;
            p.axes[k]=uint32_t(starts[k])|(out.dims[k]<<16);
            p.axes[4+k]=x.dims[k];
        }
    } else {
        p.flags=2u;
        for (size_t k=0;k<rank;++k) {
            if (x.dims[k]>0x3ffu || out.dims[k]>0x3ffu || uint32_t(starts[k])>0x3ffu) return false;
            p.axes[k]=x.dims[k]|(out.dims[k]<<10)|(uint32_t(starts[k])<<20);
        }
    }
    out.y=out.x;
    return true;
}

inline bool pad(const Value &x,const std::vector<uint32_t> &before,const std::vector<uint32_t> &after,
                float value,Value &out)
{
    if (!floatTensor(x) || !floatTensor(out) || x.bits!=out.bits || std::isnan(value)) return false;
    const auto rank=x.dims.size();
    if (out.dims.size()!=rank || before.size()!=rank || after.size()!=rank) return false;
    for (size_t k=0;k<rank;++k)
        if (uint64_t(x.dims[k])+before[k]+after[k]!=out.dims[k]) return false;
    auto &p=out.params;
    p={out.elements,x.elements,x.elements,uint32_t(Value::Pad),uint32_t(rank),floatBits(value),0,0};
    if (rank==1) {
        p.flags=1u;
        p.axes[0]=before[0];
        p.axes[1]=x.dims[0];
    } else if (rank<=4) {
        for (size_t k=0;k<rank;++k) {
            if (before[k]>0xffffu || out.dims[k]>0xffffu) return false;
            p.axes[k]=before[k]|(out.dims[k]<<16);
            p.axes[4+k]=x.dims[k];
        }
    } else {
        p.flags=2u;
        for (size_t k=0;k<rank;++k) {
            if (x.dims[k]>0x3ffu || out.dims[k]>0x3ffu || before[k]>0x3ffu) return false;
            p.axes[k]=x.dims[k]|(out.dims[k]<<10)|(before[k]<<20);
        }
    }
    out.y=out.x;
    return true;
}

struct Window2D {
    uint32_t strideH=1,strideW=1;
    uint32_t padTop=0,padBottom=0,padLeft=0,padRight=0;
    uint32_t dilationH=1,dilationW=1;
    uint32_t groups=1;
    bool countIncludePad=false;
};

inline bool conv2d(const Value &x,const Value &w,const Window2D &cfg,Value &out)
{
    if (!floatTensor(x) || !floatTensor(w) || !floatTensor(out) || x.bits!=w.bits || x.bits!=out.bits ||
        x.dims.size()!=4 || w.dims.size()!=4 || out.dims.size()!=4 ||
        !cfg.strideH || !cfg.strideW || !cfg.dilationH || !cfg.dilationW || !cfg.groups) return false;
    const auto n=x.dims[0],cIn=x.dims[1],hIn=x.dims[2],wIn=x.dims[3];
    const auto cOut=w.dims[0],cInG=w.dims[1],kH=w.dims[2],kW=w.dims[3];
    const auto hOut=out.dims[2],wOut=out.dims[3];
    if (cIn%cfg.groups || cOut%cfg.groups || cIn/cfg.groups!=cInG || out.dims[0]!=n || out.dims[1]!=cOut ||
        hIn>0xffffu || wIn>0xffffu || hOut>0xffffu || wOut>0xffffu || kH>0xffffu || kW>0xffffu ||
        cfg.strideH>0xffffu || cfg.strideW>0xffffu || cfg.padTop>0xffffu || cfg.padLeft>0xffffu ||
        cfg.dilationH>0xffffu || cfg.dilationW>0xffffu) return false;
    const uint64_t effH=uint64_t(kH-1)*cfg.dilationH+1,effW=uint64_t(kW-1)*cfg.dilationW+1;
    const uint64_t paddedH=uint64_t(hIn)+cfg.padTop+cfg.padBottom;
    const uint64_t paddedW=uint64_t(wIn)+cfg.padLeft+cfg.padRight;
    if (paddedH<effH || paddedW<effW ||
        hOut!=(paddedH-effH)/cfg.strideH+1 || wOut!=(paddedW-effW)/cfg.strideW+1 ||
        uint64_t(hOut-1)*cfg.strideH+uint64_t(kH-1)*cfg.dilationH>INT32_MAX ||
        uint64_t(wOut-1)*cfg.strideW+uint64_t(kW-1)*cfg.dilationW>INT32_MAX ||
        uint64_t(out.elements)*cInG*kH*kW>(1ull<<30)) return false;
    auto &p=out.params;
    p={out.elements,x.elements,w.elements,uint32_t(Value::Conv2D),
       hIn|(wIn<<16),hOut|(wOut<<16),cIn,cfg.groups};
    p.axes[0]=cOut;
    p.axes[1]=kH|(kW<<16);
    p.axes[2]=cfg.strideH|(cfg.strideW<<16);
    p.axes[3]=cfg.padTop|(cfg.padLeft<<16);
    p.axes[4]=cfg.dilationH|(cfg.dilationW<<16);
    return true;
}

inline bool pool2d(const Value &x,uint32_t kH,uint32_t kW,const Window2D &cfg,bool average,Value &out)
{
    if (!floatTensor(x) || !floatTensor(out) || x.bits!=out.bits ||
        x.dims.size()!=4 || out.dims.size()!=4 || !kH || !kW ||
        !cfg.strideH || !cfg.strideW || !cfg.dilationH || !cfg.dilationW) return false;
    const auto n=x.dims[0],c=x.dims[1],hIn=x.dims[2],wIn=x.dims[3];
    const auto hOut=out.dims[2],wOut=out.dims[3];
    if (out.dims[0]!=n || out.dims[1]!=c ||
        hIn>0xffffu || wIn>0xffffu || hOut>0xffffu || wOut>0xffffu || kH>0xffffu || kW>0xffffu ||
        cfg.strideH>0xffffu || cfg.strideW>0xffffu || cfg.padTop>0xffffu || cfg.padLeft>0xffffu ||
        cfg.dilationH>0xffffu || cfg.dilationW>0xffffu || uint64_t(kH)*kW>(1ull<<24)) return false;
    const uint64_t effH=uint64_t(kH-1)*cfg.dilationH+1,effW=uint64_t(kW-1)*cfg.dilationW+1;
    const uint64_t paddedH=uint64_t(hIn)+cfg.padTop+cfg.padBottom;
    const uint64_t paddedW=uint64_t(wIn)+cfg.padLeft+cfg.padRight;
    if (paddedH<effH || paddedW<effW ||
        hOut!=(paddedH-effH)/cfg.strideH+1 || wOut!=(paddedW-effW)/cfg.strideW+1 ||
        uint64_t(hOut-1)*cfg.strideH+uint64_t(kH-1)*cfg.dilationH>INT32_MAX ||
        uint64_t(wOut-1)*cfg.strideW+uint64_t(kW-1)*cfg.dilationW>INT32_MAX ||
        uint64_t(out.elements)*kH*kW>(1ull<<30)) return false;
    auto &p=out.params;
    p={out.elements,x.elements,x.elements,uint32_t(average?Value::AvgPool2D:Value::MaxPool2D),
       hIn|(wIn<<16),hOut|(wOut<<16),c,(average && cfg.countIncludePad)?1u:0u};
    p.axes[0]=kH|(kW<<16);
    p.axes[1]=cfg.strideH|(cfg.strideW<<16);
    p.axes[2]=cfg.padTop|(cfg.padLeft<<16);
    p.axes[3]=cfg.dilationH|(cfg.dilationW<<16);
    out.y=out.x;
    return true;
}

struct Reader {
    const uint8_t *p=nullptr;
    size_t n=0;
    bool ok=true;
    bool done() const {return ok && !n;}
    uint32_t byte() {
        if (!ok || !n) {ok=false;return UINT32_MAX;}
        --n;return *p++;
    }
    bool eat(uint32_t expected) {return byte()==expected && ok;}
    Reader take(size_t size) {
        if (!ok || size>n) {ok=false;return {nullptr,0,false};}
        Reader r{p,size};
        p+=size;n-=size;
        return r;
    }
    uint32_t number() {
        const auto b=byte();
        if (!b || !ok) {ok=false;return UINT32_MAX;}
        unsigned shift=unsigned(__builtin_ctz(b))+1;
        if (shift>5 || shift-1>n) {ok=false;return UINT32_MAX;}
        uint64_t value=b;
        for (unsigned i=1;i<shift;++i) value|=uint64_t(byte())<<(i*8);
        value>>=shift;
        if (value>UINT32_MAX || (shift>1 && value<(1ull<<(7*(shift-1))))) {ok=false;return UINT32_MAX;}
        return uint32_t(value);
    }
    Reader blob() {const auto count=number();return take(count);}
    bool is(std::initializer_list<uint8_t> bytes) const {
        return ok && n==bytes.size() && !std::memcmp(p,bytes.begin(),n);
    }
};
struct Decoder {
    Reader sections[9]{};
    std::vector<std::string_view> strings,ops;
    std::vector<Reader> attrs,types,props;
    unsigned builtin=~0u,mps=~0u;
    size_t total=0;
    static bool match(const Value &value,const Tensor &t) {return !value.axisConstant && value.bits==t.bits && value.dims==t.shape;}
    bool directory(Reader file) {
        if (!file.p || file.n<10 || file.n>(16u<<20) || !file.take(5).is({77,76,239,82,13})) return false;
        unsigned producer=0;
        while (file.byte()!=0) if (++producer>128 || !file.ok) return false;
        while (file.n) {
            auto id=file.byte();
            if (id>8 || id==7 || sections[id].p) return false;
            sections[id]=file.blob();
            if (!file.ok) return false;
        }
        if (sections[5].n || (sections[6].p && !sections[6].is({1}))) return false;
        auto names=sections[0];
        auto count=names.number();
        if (!count || count>4096) return false;
        std::vector<uint32_t> lengths;
        for (unsigned i=0;i<count;++i) lengths.push_back(names.number());
        while (!lengths.empty()) {
            auto s=names.take(lengths.back());
            if (!s.n || s.n>1024 || s.p[s.n-1] || std::memchr(s.p,0,s.n-1)) return false;
            strings.emplace_back(reinterpret_cast<const char *>(s.p),s.n-1);
            lengths.pop_back();
        }
        if (!names.done()) return false;
        auto d=sections[1];
        if (d.number()!=2) return false;
        for (unsigned i=0;i<2;++i) {
            auto a=d.number();
            if ((a>>1)>=count) return false;
            auto text=strings[a>>1];
            if (text=="builtin" && !(a&1)) builtin=i;
            else if (text=="mps" && (a&1) && d.eat(7) && d.blob().is({3,7,9})) mps=i;
            else return false;
        }
        auto opCount=d.number();
        if (builtin>1 || mps>1 || opCount<3 || opCount>64 || d.number()!=mps || d.number()!=opCount)
            return false;
        while (opCount--) {
            auto tag=d.number();
            if (!(tag&1) || (tag>>1)>=count) return false;
            ops.push_back(strings[tag>>1]);
        }
        auto offsets=sections[3],pool=sections[2],properties=sections[8];
        const auto na=offsets.number(),nt=offsets.number(),np=properties.number();
        if (!d.done() || na>8192 || nt>2048 || np>2048) return false;
        auto entries=[&](std::vector<Reader> &to,unsigned size) {
            if (offsets.number()!=builtin || offsets.number()!=size) return false;
            while (size--) {
                auto field=offsets.number();
                if (!(field&1) || field<3) return false;
                to.push_back(pool.take(field>>1));
                if (!pool.ok) return false;
            }
            return true;
        };
        if (!entries(attrs,na) || !entries(types,nt) || !offsets.done() || !pool.done()) return false;
        for (unsigned i=0;i<np;++i) props.push_back(properties.blob());
        return properties.done();
    }
    bool tensor(uint32_t index,Value &value,bool constantType=false) {
        if (index>=types.size()) return false;
        auto t=types[index];
        if (t.number()!=13) return false;
        auto rank=t.number();
        if (!rank || rank>8) return false;
        unsigned elements=1;
        for (unsigned i=0;i<rank;++i) {
            auto dim=t.number();
            if (!dim || (dim&1) || (dim>>1)>(1u<<24)/elements) return false;
            value.dims.push_back(dim>>1);
            elements*=dim>>1;
        }
        auto id=t.number();
        if (!t.done() || id>=types.size()) return false;
        value.axisConstant=constantType && rank==1 && elements<=8 && types[id].is({1,6,2});
        value.bits=value.axisConstant || types[id].is({11}) ? 32u : types[id].is({9}) ? 16u : 0u;
        value.elements=elements;
        total+=value.bytes();
        return value.bits && total<=(128u<<20);
    }
    bool line(Reader &r,std::string_view &op,unsigned &mask,Reader &property) const {
        auto index=r.number();
        if (index>=ops.size()) return false;
        op=ops[index];
        mask=r.byte();
        if (r.number()>=attrs.size()) return false;
        if (mask&64) {
            auto id=r.number();
            if (id>=props.size()) return false;
            property=props[id];
        }
        return r.ok;
    }
    bool scope(Reader &r,std::string_view name,Reader &property) const {
        std::string_view op;
        unsigned mask;
        if (r.number()!=2 || !line(r,op,mask,property) || op!=name || mask!=0x50 ||
            r.number()!=3 || !r.eat(4)) return false;
        auto body=r.blob();
        if (!r.done() || body.number()!=1) return false;
        r=body;
        return true;
    }
    bool flag(Reader &p,bool &v) const {
        auto index=p.number();
        if (!(index&1) || (index>>1)>=attrs.size()) return false;
        auto a=attrs[index>>1];
        if (a.number()!=8) return false;
        auto type=a.number();
        if (type>=types.size() || !types[type].is({1,9})) return false;
        unsigned b=a.byte();v=b==1;
        return b<2 && a.done();
    }
    bool constant(Reader p,uint32_t type,Value &v) const {
        auto id=p.number();
        if (!p.done() || id>=attrs.size()) return false;
        auto a=attrs[id];
        if (a.number()!=18 || a.number()!=type) return false;
        auto blob=a.blob();
        if (!a.done() || (blob.n!=v.bytes() && blob.n!=v.bits/8)) return false;
        v.data.resize(v.bytes());
        for (size_t off=0;off<v.bytes();off+=blob.n) std::memcpy(v.data.data()+off,blob.p,blob.n);
        v.op=Value::Constant;
        return true;
    }
    bool signature(Reader p,const Reflection &sig,std::vector<unsigned> &ids) const {
        const auto inputs=p.number(),type=p.number(),outputs=p.number(),name=p.number();
        if (!(inputs&1) || (inputs>>1)>=attrs.size() || !(outputs&1) || (outputs>>1)>=attrs.size() ||
            type>=attrs.size() || name>=attrs.size() || p.number()!=0 || !p.done()) return false;
        auto symbol=attrs[name],signature=attrs[type];
        if (symbol.number()!=2 || signature.number()!=6) return false;
        auto index=symbol.number(),fn=signature.number();
        if (!symbol.done() || !signature.done() || index>=strings.size() || strings[index]!=sig.name ||
            fn>=types.size()) return false;
        auto f=types[fn];
        if (f.number()!=2) return false;
        for (auto *list:{&sig.inputs,&sig.outputs}) {
            if (f.number()!=list->size()) return false;
            for (size_t i=0;i<list->size();++i) ids.push_back(f.number());
        }
        return f.done();
    }
    bool read(Program &program) {
        Reader r=sections[4],p{};
        std::vector<unsigned> ids;
        auto &sig=program.signature;
        if (sig.name!="main" || sig.inputs.empty() || sig.outputs.empty() ||
            sig.inputs.size()+sig.outputs.size()>31 || !scope(r,"module",p) || !p.is({1,1}) ||
            r.number()!=0 || !scope(r,"func",p) || !signature(p,sig,ids)) return false;
        auto numValues=r.number(),header=r.number(),args=r.number();
        if (numValues>512 || !(header&1) || header<3 || header>1025 || args!=sig.inputs.size() ||
            numValues!=args+(header>>1)-1) return false;
        std::vector<unsigned> valueTypes;
        for (unsigned i=0;i<args;++i) {
            Value v{};
            auto type=r.number();
            if (type!=2*ids[i] || !tensor(type>>1,v) || !match(v,sig.inputs[i])) return false;
            valueTypes.push_back(type>>1);
            program.values.push_back(std::move(v));
        }
        if (!r.eat(0)) return false;
        for (unsigned i=args;i<=numValues;++i) {
            std::string_view op;
            Reader prop{};
            unsigned mask=0;
            if (!line(r,op,mask,prop)) return false;
            if (i==numValues) {
                if (op!="return" || mask!=4 || r.number()!=sig.outputs.size()) return false;
                for (unsigned j=0;j<sig.outputs.size();++j) {
                    auto source=r.number();
                    if (source>=i || valueTypes[source]!=ids[args+j] ||
                        !match(program.values[source],sig.outputs[j])) return false;
                    program.outputs.push_back(source);
                }
                return r.done();
            }
            if (r.number()!=1) return false;
            auto type=r.number();
            Value v{};
            if (!tensor(type,v,op=="constant")) return false;
            if (op=="constant") {
                if (mask!=0x42 || !constant(prop,type,v)) return false;
            } else {
                static constexpr struct {std::string_view name; Value::Op code; unsigned arity;} operations[]={
                    {"add",Value::Add,2},{"multiply",Value::Multiply,2},{"subtract",Value::Subtract,2},
                    {"relu",Value::Relu,1},{"matmul",Value::Matmul,2},{"divide",Value::Divide,2},
                    {"maximum",Value::Maximum,2},{"minimum",Value::Minimum,2},{"absolute",Value::Absolute,1},
                    {"square",Value::Square,1},{"square_root",Value::SquareRoot,1},{"floor",Value::Floor,1},
                    {"ceil",Value::Ceil,1},{"round",Value::Round,1},{"sign",Value::Sign,1},
                    {"exponent",Value::Exponent,1},{"logarithm",Value::Logarithm,1},
                    {"reduction_sum",Value::ReduceSum,2},{"reduction_mean",Value::ReduceMean,2},
                    {"reduction_min",Value::ReduceMin,2},{"reduction_max",Value::ReduceMax,2},
                    {"reduction_prod",Value::ReduceProduct,2},{"tanh",Value::Tanh,1},{"sigmoid",Value::Sigmoid,1},
                    {"reciprocal_square_root",Value::ReciprocalSquareRoot,1},{"reciprocal",Value::Reciprocal,1},
                };
                unsigned arity=0;
                for (const auto &entry:operations) if (op==entry.name) {
                    v.op=entry.code;
                    arity=entry.arity;
                    break;
                }
                const bool extrema=v.op==Value::ReduceMin || v.op==Value::ReduceMax;
                const bool reduce=v.op==Value::ReduceSum || v.op==Value::ReduceMean || v.op==Value::ReduceProduct || extrema;
                if (!arity || mask!=((v.op==Value::Matmul || reduce)?0x46:6) || r.number()!=arity) return false;
                v.x=r.number();
                v.y=arity==1?v.x:r.number();
                if (v.x>=i || v.y>=i) return false;
                const auto &a=program.values[v.x],&b=program.values[v.y];
                if (a.axisConstant || v.bits!=a.bits || (!reduce && (b.axisConstant || v.bits!=b.bits))) return false;
                v.params={v.elements,a.elements,b.elements,uint32_t(v.op)};
                if (reduce) {
                    // Only the exact keep-dimensions properties emitted by
                    // the package builder for these value-only reductions.
                    if (!(extrema ? prop.is({11,1}) : prop.is({11})) || !reduction(a,b,v)) return false;
                } else if (v.op==Value::Matmul) {
                    if (!flag(prop,v.transposeX) || !flag(prop,v.transposeY) || !prop.done() ||
                        !matmul(a,b,v.transposeX,v.transposeY,v)) return false;
                } else if (!elementwise(a,b,v)) return false;
            }
            valueTypes.push_back(type);
            program.values.push_back(std::move(v));
        }
        return false;
    }
};
}
inline bool decode(const uint8_t *bytes,size_t length,const Reflection &sig,Program &out) {
    graph::Decoder d;
    Program plan{sig,{},{}};
    if (!d.directory({bytes,length}) || !d.read(plan)) return false;
    out=std::move(plan);
    return true;
}
}
