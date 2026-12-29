// SPDX-License-Identifier: BSD-2-Clause-Patent
#include <metal_stdlib>
using namespace metal;

// Dense contiguous MPS values. Host validation proves element counts,
// singleton broadcast, matrix contraction dimensions and all byte ranges.
// Dispatches use a full SIMD group with a guard on the final group.
struct Params { uint count, left, right, operation, rows, columns, inner, flags, axes[8]; };

// Shapes are in MPS row-major order. Omitted and singleton axes leave
// that operand's strides unchanged. Dense suffixes need only a remainder.
inline uint2 indices(constant Params &p, uint i)
{
    if (!p.rows) return uint2(i%p.left,i%p.right);
    uint2 index=0, stride=1;
    for (uint k=0;k<p.rows;++k) {
        const uint extent=p.axes[k], digit=i%extent;
        i/=extent;
        if (p.flags&(1u<<k))      { index.x+=digit*stride.x; stride.x*=extent; }
        if (p.flags&(256u<<k))    { index.y+=digit*stride.y; stride.y*=extent; }
    }
    return index;
}
// Reconstruct a dense input offset from the independent linear output
// and reduction indices. Bit zero always selects the innermost axis.
inline uint reductionIndex(constant Params &p, uint i, uint j)
{
    uint index=0, stride=1;
    for (uint k=0;k<p.rows;++k) {
        const uint extent=p.axes[k];
        const bool reduce=(p.flags&(1u<<k))!=0;
        uint digit=reduce ? j : i;
        index+=stride*(digit%extent);
        digit/=extent;
        j=reduce ? digit : j;
        i=reduce ? i : digit;
        stride*=extent;
    }
    return index;
}
inline float combine(float total, float value, uint operation)
{
    if (operation==21) return min(total,value);
    if (operation==22) return max(total,value);
    if (operation==23) return total*value;
    return total+value;
}

// A negative exponent keeps either sign in range. Use the odd Taylor
// polynomial close to zero, where subtracting two near-ones loses bits.
inline float hyperbolicTangent(float x)
{
    if (abs(x)<0.25f) {
        float v=x*x;
        float slope=fma(v,62.f/2835.f,-17.f/315.f);
        slope=fma(v,slope,2.f/15.f);
        slope=fma(v,slope,-1.f/3.f);
        return x*fma(v,slope,1.f);
    }
    float e=exp(-2.f*abs(x));
    return (x<0.f ? e-1.f : 1.f-e)/(1.f+e);
}
inline float logistic(float x)
{
    float e=exp(-abs(x));
    return (x<0.f ? e : 1.f)/(1.f+e);
}
// Abramowitz & Stegun 7.1.26 in erfc form avoids cancellation for negative x.
inline float geluExact(float x)
{
    const float u=x*0.70710678118654752440f;
    const float ax=abs(u);
    if (ax>6.f) return x>0.f ? x : 0.f;
    const float t=1.f/fma(0.3275911f,ax,1.f);
    float poly=1.061405429f;
    poly=fma(poly,t,-1.453152027f);
    poly=fma(poly,t, 1.421413741f);
    poly=fma(poly,t,-0.284496736f);
    poly=fma(poly,t, 0.254829592f);
    const float erfcAx=poly*t*exp(-ax*ax);
    const float cdf=u<0.f ? 0.5f*erfcAx : 1.f-0.5f*erfcAx;
    return x*cdf;
}
inline float geluTanh(float x)
{
    constexpr float kBeta=0.79788456080286535588f;
    const float inner=kBeta*fma(0.044715f*x*x,x,x);
    return 0.5f*x*(1.f+hyperbolicTangent(inner));
}
#define XM_NETWORK(TYPE, NAME) \
kernel void NAME(device const TYPE *x [[buffer(0)]],device const TYPE *y [[buffer(1)]], \
                 device TYPE *z [[buffer(2)]],constant Params &p [[buffer(3)]], \
                 uint i [[thread_position_in_grid]]) { \
    if (i>=p.count) return; \
    if (p.operation==6) { \
        const uint mn=p.rows*p.columns, bIdx=i/mn, rem=i%mn; \
        const uint row=rem/p.columns, column=rem%p.columns; \
        uint bA=0, bB=0; \
        if (p.axes[0]) { \
            uint t=bIdx, sA=1, sB=1; \
            for (uint k=0;k<p.axes[1];++k) { \
                const uint d=p.axes[2+k], digit=t%d; \
                t/=d; \
                if (p.flags&(1u<<(8u+k)))  { bA+=digit*sA; sA*=d; } \
                if (p.flags&(1u<<(12u+k))) { bB+=digit*sB; sB*=d; } \
            } \
        } \
        const uint baseA=bA*(p.rows*p.inner), baseB=bB*(p.inner*p.columns); \
        float sum=0.f; \
        for (uint j=0;j<p.inner;++j) { \
            uint a=baseA+((p.flags&1u)?j*p.rows+row:row*p.inner+j); \
            uint b=baseB+((p.flags&2u)?column*p.inner+j:j*p.columns+column); \
            sum=fma(float(x[a]),float(y[b]),sum); \
        } \
        z[i]=TYPE(sum); \
    } else if (p.operation>=19 && p.operation<=23) { \
        float total=p.operation==21 ? INFINITY : p.operation==22 ? -INFINITY : p.operation==23 ? 1.f : 0.f; \
        if (p.columns) { \
            const uint base=(i/p.columns)*(p.columns*p.inner)+i%p.columns; \
            for (uint j=0;j<p.inner;++j) total=combine(total,float(x[base+j*p.columns]),p.operation); \
        } else { \
            for (uint j=0;j<p.inner;++j) total=combine(total,float(x[reductionIndex(p,i,j)]),p.operation); \
        } \
        z[i]=TYPE(p.operation==20 ? total/float(p.inner) : total); \
    } else if (p.operation==28) { \
        const uint block=p.rows*p.columns, base=(i/block)*block+(i%p.columns); \
        float maxVal=-INFINITY; \
        for (uint j=0;j<p.rows;++j) maxVal=max(maxVal,float(x[base+j*p.columns])); \
        float sum=0.f; \
        for (uint j=0;j<p.rows;++j) sum+=exp(float(x[base+j*p.columns])-maxVal); \
        z[i]=TYPE(exp(float(x[i])-maxVal)/sum); \
    } else if (p.operation==29) { \
        const float v=float(x[i]); \
        z[i]=TYPE((p.flags&1u) ? geluTanh(v) : geluExact(v)); \
    } else if (p.operation==30) { \
        const uint block=p.rows*p.columns, base=(i/block)*block+(i%p.columns); \
        const float eps=as_type<float>(p.axes[0]), x0=float(x[base]); \
        float sum=0.f; \
        for (uint j=1;j<p.rows;++j) sum+=float(x[base+j*p.columns])-x0; \
        const float mean=x0+sum/float(p.rows); \
        float var=0.f; \
        for (uint j=0;j<p.rows;++j) { \
            const float d=float(x[base+j*p.columns])-mean; \
            var=fma(d,d,var); \
        } \
        var/=float(p.rows); \
        z[i]=TYPE((float(x[i])-mean)*rsqrt(var+eps)); \
    } else if (p.operation==31) { \
        uint rem=i, src=0; \
        for (int k=int(p.rows)-1;k>=0;--k) { \
            const uint pk=(p.flags>>(4u*uint(k)))&0xfu; \
            const uint dim=p.axes[pk]; \
            uint inStride=1; \
            for (int m=int(p.rows)-1;m>int(pk);--m) inStride*=p.axes[m]; \
            src+=(rem%dim)*inStride; \
            rem/=dim; \
        } \
        z[i]=x[src]; \
    } else if (p.operation==32) { \
        z[i]=x[i]; \
    } else if (p.operation==33) { \
        const uint total=p.rows+p.columns, rem=i%p.inner, t=i/p.inner; \
        const uint slice=t%total, outer=t/total; \
        if (slice<p.rows) z[i]=x[(outer*p.rows+slice)*p.inner+rem]; \
        else z[i]=y[(outer*p.columns+(slice-p.rows))*p.inner+rem]; \
    } else if (p.operation==34) { \
        uint src=0, rem=i, inStride=1; \
        if (p.flags==1u) { \
            src=i+p.axes[0]; \
        } else if (p.flags==0u) { \
            for (int k=int(p.rows)-1;k>=0;--k) { \
                const uint packed=p.axes[k], start=packed&0xffffu, outDim=packed>>16; \
                src+=((rem%outDim)+start)*inStride; \
                rem/=outDim; \
                inStride*=p.axes[4+k]; \
            } \
        } else { \
            for (int k=int(p.rows)-1;k>=0;--k) { \
                const uint packed=p.axes[k], inDim=packed&0x3ffu, outDim=(packed>>10)&0x3ffu, start=(packed>>20)&0x3ffu; \
                src+=((rem%outDim)+start)*inStride; \
                rem/=outDim; \
                inStride*=inDim; \
            } \
        } \
        z[i]=x[src]; \
    } else if (p.operation==35) { \
        const float fill=as_type<float>(p.columns); \
        uint src=0, rem=i, inStride=1; \
        bool inside=true; \
        if (p.flags==1u) { \
            const uint padBefore=p.axes[0], inDim=p.axes[1]; \
            if (i<padBefore || i>=padBefore+inDim) inside=false; \
            else src=i-padBefore; \
        } else if (p.flags==0u) { \
            for (int k=int(p.rows)-1;k>=0;--k) { \
                const uint packed=p.axes[k], padBefore=packed&0xffffu, outDim=packed>>16, inDim=p.axes[4+k]; \
                const uint digit=rem%outDim; \
                rem/=outDim; \
                if (digit<padBefore || digit>=padBefore+inDim) inside=false; \
                else src+=(digit-padBefore)*inStride; \
                inStride*=inDim; \
            } \
        } else { \
            for (int k=int(p.rows)-1;k>=0;--k) { \
                const uint packed=p.axes[k], inDim=packed&0x3ffu, outDim=(packed>>10)&0x3ffu, padBefore=(packed>>20)&0x3ffu; \
                const uint digit=rem%outDim; \
                rem/=outDim; \
                if (digit<padBefore || digit>=padBefore+inDim) inside=false; \
                else src+=(digit-padBefore)*inStride; \
                inStride*=inDim; \
            } \
        } \
        z[i]=inside ? x[src] : TYPE(fill); \
    } else if (p.operation==36) { \
        const uint hIn=p.rows&0xffffu, wIn=p.rows>>16; \
        const uint hOut=p.columns&0xffffu, wOut=p.columns>>16; \
        const uint cIn=p.inner, groups=p.flags, cOut=p.axes[0]; \
        const uint kH=p.axes[1]&0xffffu, kW=p.axes[1]>>16; \
        const uint sH=p.axes[2]&0xffffu, sW=p.axes[2]>>16; \
        const uint pTop=p.axes[3]&0xffffu, pLeft=p.axes[3]>>16; \
        const uint dH=p.axes[4]&0xffffu, dW=p.axes[4]>>16; \
        const uint ow=i%wOut, oh=(i/wOut)%hOut, oc=(i/(wOut*hOut))%cOut, n=i/(wOut*hOut*cOut); \
        const uint cInG=cIn/groups, cOutG=cOut/groups, g=oc/cOutG; \
        const uint xBase=(n*cIn+g*cInG)*hIn*wIn, wBase=oc*cInG*kH*kW; \
        float sum=0.f; \
        for (uint ic=0;ic<cInG;++ic) \
            for (uint kh=0;kh<kH;++kh) { \
                const int ih=int(oh*sH+kh*dH)-int(pTop); \
                if (ih<0 || uint(ih)>=hIn) continue; \
                for (uint kw=0;kw<kW;++kw) { \
                    const int iw=int(ow*sW+kw*dW)-int(pLeft); \
                    if (iw<0 || uint(iw)>=wIn) continue; \
                    sum=fma(float(x[xBase+(ic*hIn+uint(ih))*wIn+uint(iw)]), \
                            float(y[wBase+(ic*kH+kh)*kW+kw]),sum); \
                } \
            } \
        z[i]=TYPE(sum); \
    } else if (p.operation==37 || p.operation==38) { \
        const uint hIn=p.rows&0xffffu, wIn=p.rows>>16; \
        const uint hOut=p.columns&0xffffu, wOut=p.columns>>16; \
        const uint kH=p.axes[0]&0xffffu, kW=p.axes[0]>>16; \
        const uint sH=p.axes[1]&0xffffu, sW=p.axes[1]>>16; \
        const uint pTop=p.axes[2]&0xffffu, pLeft=p.axes[2]>>16; \
        const uint dH=p.axes[3]&0xffffu, dW=p.axes[3]>>16; \
        const uint ow=i%wOut, oh=(i/wOut)%hOut, nc=i/(wOut*hOut); \
        const uint xBase=nc*hIn*wIn; \
        float acc=p.operation==37 ? -INFINITY : 0.f; \
        uint validCount=0; \
        for (uint kh=0;kh<kH;++kh) { \
            const int ih=int(oh*sH+kh*dH)-int(pTop); \
            if (ih<0 || uint(ih)>=hIn) continue; \
            for (uint kw=0;kw<kW;++kw) { \
                const int iw=int(ow*sW+kw*dW)-int(pLeft); \
                if (iw<0 || uint(iw)>=wIn) continue; \
                const float v=float(x[xBase+uint(ih)*wIn+uint(iw)]); \
                acc=p.operation==37 ? max(acc,v) : acc+v; \
                ++validCount; \
            } \
        } \
        if (p.operation==37) z[i]=TYPE(validCount ? acc : 0.f); \
        else { \
            const uint denom=(p.flags&1u) ? (kH*kW) : validCount; \
            z[i]=TYPE(denom ? acc/float(denom) : 0.f); \
        } \
    } else { \
        const uint2 at=indices(p,i); \
        TYPE a=x[at.x], b=y[at.y]; \
        switch (p.operation) { \
        case 2: z[i]=a+b; break; \
        case 3: z[i]=a*b; break; \
        case 4: z[i]=a-b; break; \
        case 5: z[i]=max(a,TYPE(0)); break; \
        case 7: z[i]=a/b; break; \
        case 8: z[i]=max(a,b); break; \
        case 9: z[i]=min(a,b); break; \
        case 10: z[i]=abs(a); break; \
        case 11: z[i]=a*a; break; \
        case 12: z[i]=sqrt(a); break; \
        case 13: z[i]=floor(a); break; \
        case 14: z[i]=ceil(a); break; \
        case 15: z[i]=round(a); break; \
        case 16: z[i]=a>0?TYPE(1):a<0?TYPE(-1):a; break; \
        case 17: z[i]=TYPE(exp(float(a))); break; \
        case 18: z[i]=TYPE(log(float(a))); break; \
        case 24: z[i]=TYPE(hyperbolicTangent(float(a))); break; \
        case 25: z[i]=TYPE(logistic(float(a))); break; \
        case 26: z[i]=TYPE(rsqrt(float(a))); break; \
        case 27: z[i]=TYPE(1.f/float(a)); break; \
        } \
    } \
}
XM_NETWORK(float,xmetal_network_f32)
XM_NETWORK(half,xmetal_network_f16)
