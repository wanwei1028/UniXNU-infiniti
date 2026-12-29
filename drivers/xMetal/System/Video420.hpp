// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include <cstddef>
#include <cstdint>
#include <cstring>
#if defined(__APPLE__)
#include <dispatch/dispatch.h>
#endif
#if defined(__aarch64__) && defined(__ARM_NEON)
#include <arm_neon.h>
#endif

namespace xmetal::driver::video420 {
inline constexpr unsigned combinedFormat=500, combined444Format=503, rgb8Format=540, rgb10Format=543;
constexpr bool combinedSamplingFormat(unsigned long format)
{
    return format==combinedFormat || format==combined444Format;
}
constexpr bool planarFormat(unsigned long format)
{
    return combinedSamplingFormat(format) || format==rgb8Format || format==rgb10Format;
}

constexpr size_t chromaExtent(size_t lumaExtent) noexcept
{
    return lumaExtent / 2 + (lumaExtent & 1);
}

// RGB8_420_2P (540) stores unconverted (R=Cr, G=Y, B=Cb, A=255) in RGBA8.
// VideoToolbox applies the color matrix in its own fragment shader.
template<class Emit>
inline bool visitRGB8(const uint8_t *luma,size_t yPitch,const uint8_t *uv,size_t uvPitch,
                      size_t width,size_t height,size_t x0,size_t y0,size_t x1,size_t y1,Emit emit)
{
    for (size_t y=y0;y<y1;++y) {
        const auto t=y/2;
        const auto v=(y&1) ? (t+1<height/2 ? t+1:t) : (t ? t-1:t);
        const auto *yRow=luma+y*yPitch;
        const auto *row=uv+t*uvPitch;
        const auto *other=uv+v*uvPitch;
        for (size_t x=x0;x<x1;++x) {
            const size_t i=x&~size_t(1);
            const size_t j=(x&1) ? (i+2<width ? i+2:i) : (i ? i-2:i);
            auto channel=[&](size_t c) -> uint32_t {
                return uint32_t((9*row[i+c]+3*(row[j+c]+other[i+c])+other[j+c]+8)>>4);
            };
            const uint32_t cr=channel(1), yy=yRow[x], cb=channel(0);
            if (!emit(x,y,0xff000000u | (cb<<16) | (yy<<8) | cr))
                return false;
        }
    }
    return true;
}

inline void loadRGB8(const uint8_t *luma,size_t yPitch,const uint8_t *uv,size_t uvPitch,
                     size_t width,size_t height,uint8_t *pixels,size_t pitch)
{
    visitRGB8(luma,yPitch,uv,uvPitch,width,height,0,0,width,height,[&](size_t x,size_t y,uint32_t value) {
        reinterpret_cast<uint32_t *>(pixels+y*pitch)[x]=value;
        return true;
    });
}

inline void storeRGB8(uint8_t *luma,size_t yPitch,uint8_t *uv,size_t uvPitch,
                      size_t width,size_t height,const uint8_t *pixels,size_t pitch,bool loaded)
{
    constexpr size_t tile=32;
    bool clean[2][16384/tile];
    auto classify=[&](size_t y) {
        const auto endY=y+tile<height ? y+tile : height;
        for (size_t x=0;x<width;x+=tile) {
            const auto endX=x+tile<width ? x+tile : width;
            clean[y/tile%2][x/tile]=visitRGB8(luma,yPitch,uv,uvPitch,width,height,x,y,endX,endY,
                [&](size_t i,size_t j,uint32_t value) {
                    return reinterpret_cast<const uint32_t *>(pixels+j*pitch)[i]==value;
                });
        }
    };
    if (loaded) classify(0);
    for (size_t y=0;y+1<height;y+=2) {
        if (loaded && !(y%tile) && y+tile<height) classify(y+tile);
        const auto *a=reinterpret_cast<const uint32_t *>(pixels+y*pitch);
        const auto *b=reinterpret_cast<const uint32_t *>(pixels+(y+1)*pitch);
        auto *top=luma+y*yPitch;
        auto *bottom=luma+(y+1)*yPitch;
        auto *pair=uv+(y/2)*uvPitch;
        for (size_t x=0;x+1<width;x+=2) {
            if (loaded && clean[y/tile%2][x/tile]) continue;
            top[x]=uint8_t((a[x]>>8)&0xffu);
            top[x+1]=uint8_t((a[x+1]>>8)&0xffu);
            bottom[x]=uint8_t((b[x]>>8)&0xffu);
            bottom[x+1]=uint8_t((b[x+1]>>8)&0xffu);
            auto average=[&](unsigned shift) {
                auto code=[shift](uint32_t p) { return (p>>shift)&0xffu; };
                return uint8_t((code(a[x])+code(a[x+1])+code(b[x])+code(b[x+1])+2u)>>2);
            };
            pair[x]=average(16);
            pair[x+1]=average(0);
        }
    }
}

// RGB10_420_2P stores G and interleaved B,R in the high bits of 16-bit
// words. Color conversion, if requested, belongs to the fragment shader.
template<class Emit>
inline bool visitRGB10(const uint8_t *g,size_t gPitch,const uint8_t *br,size_t brPitch,
                       size_t width,size_t height,size_t x0,size_t y0,size_t x1,size_t y1,Emit emit)
{
    for (size_t y=y0;y<y1;++y) {
        const auto t=y/2;
        const auto v=(y&1) ? (t+1<height/2 ? t+1:t) : (t ? t-1:t);
        const auto *green=reinterpret_cast<const uint16_t *>(g+y*gPitch);
        const auto *row=reinterpret_cast<const uint16_t *>(br+t*brPitch);
        const auto *other=reinterpret_cast<const uint16_t *>(br+v*brPitch);
        for (size_t x=x0;x<x1;++x) {
            const size_t i=x&~size_t(1);
            const size_t j=(x&1) ? (i+2<width ? i+2:i) : (i ? i-2:i);
            auto channel=[&](size_t c) -> uint32_t {
                return (9*(row[i+c]>>6)+3*((row[j+c]>>6)+(other[i+c]>>6))+(other[j+c]>>6)+8)>>4;
            };
            if (!emit(x,y,0xc0000000u | (channel(0)<<20) | ((green[x]>>6)<<10) | channel(1)))
                return false;
        }
    }
    return true;
}

inline void loadRGB10(const uint8_t *g,size_t gPitch,const uint8_t *br,size_t brPitch,
                      size_t width,size_t height,uint8_t *pixels,size_t pitch)
{
    visitRGB10(g,gPitch,br,brPitch,width,height,0,0,width,height,[&](size_t x,size_t y,uint32_t value) {
        reinterpret_cast<uint32_t *>(pixels+y*pitch)[x]=value;
        return true;
    });
}

inline void storeRGB10(uint8_t *g,size_t gPitch,uint8_t *br,size_t brPitch,
                       size_t width,size_t height,const uint8_t *pixels,size_t pitch,bool loaded)
{
    // Apple resolves 32x32 tiles. Re-filtering a clean tile on Load would
    // blur it. Check one tile row ahead before overwriting neighbor taps.
    constexpr size_t tile=32;
    bool clean[2][16384/tile];
    auto classify=[&](size_t y) {
        const auto endY=y+tile<height ? y+tile : height;
        for (size_t x=0;x<width;x+=tile) {
            const auto endX=x+tile<width ? x+tile : width;
            clean[y/tile%2][x/tile]=visitRGB10(g,gPitch,br,brPitch,width,height,x,y,endX,endY,
                [&](size_t i,size_t j,uint32_t value) {
                    return reinterpret_cast<const uint32_t *>(pixels+j*pitch)[i]==value;
                });
        }
    };
    if (loaded) classify(0);
    for (size_t y=0;y<height;y+=2) {
        if (loaded && !(y%tile) && y+tile<height) classify(y+tile);
        const auto *a=reinterpret_cast<const uint32_t *>(pixels+y*pitch);
        const auto *b=reinterpret_cast<const uint32_t *>(pixels+(y+1)*pitch);
        auto *top=reinterpret_cast<uint16_t *>(g+y*gPitch);
        auto *bottom=reinterpret_cast<uint16_t *>(g+(y+1)*gPitch);
        auto *pair=reinterpret_cast<uint16_t *>(br+(y/2)*brPitch);
        for (size_t x=0;x<width;x+=2) {
            if (loaded && clean[y/tile%2][x/tile]) continue;
            for (size_t i=x;i<x+2;++i) {
                top[i]=uint16_t((a[i]>>4)&0xffc0);
                bottom[i]=uint16_t((b[i]>>4)&0xffc0);
            }
            auto average=[&](unsigned shift) {
                auto code=[shift](uint32_t p) { return (p>>shift)&1023; };
                return uint16_t(((code(a[x])+code(a[x+1])+code(b[x])+code(b[x+1])+2)>>2)<<6);
            };
            pair[x]=average(20);
            pair[x+1]=average(0);
        }
    }
}
enum class Matrix : uint8_t { None, BT601, BT709, BT2020 };
struct Transform {
    int16_t cb[3],cr[3];
    bool full;
};
// Fixed point coefficients verified against Apple Metal for 420f/v and 444f/v.
// See NativeMetalYCbCr.rs::coefficients for the hardware matrix convention.
constexpr Transform transform(bool full, Matrix m)
{
    if (full) {
        if (m==Matrix::BT709) return {{-1,-1534,15201},{12900,-3835,1},true};
        if (m==Matrix::BT2020) return {{0,-1348,15412},{12080,-4680,-1},true};
        return {{-8,-2816,14518},{11483,-5850,8},true};
    }
    if (m==Matrix::BT709) return {{-1,-1753,17373},{14743,-4383,1},false};
    if (m==Matrix::BT2020) return {{0,-1540,17614},{13806,-5349,-1},false};
    return {{-9,-3218,16591},{13123,-6686,9},false};
}

// All 2049 levels are represented exactly in binary16. No floating-point
// environment dependence when converting the quantized RGB values.
inline uint16_t binary16(unsigned v)
{
    if (!v) return 0;
    const auto exponent=31u-unsigned(__builtin_clz(v));
    return uint16_t(((exponent+3)<<10) + ((v<<10)>>exponent));
}

inline void emitPixel(const Transform &t,int y,int cb,int cr,uint16_t *dst)
{
    const int base=t.full ? 256*((y*32768+127)/255) : 9576*(4*y-64);
    for (unsigned c=0;c<3;++c) {
        const int v=base+cb*t.cb[c]+cr*t.cr[c]+2048;
        dst[c]=binary16(v<=0 ? 0u : v>=(2048<<12) ? 2048u : unsigned(v)>>12);
    }
    dst[3]=0x3c00;
}

inline void pixel(const Transform &t,const uint8_t *luma,const uint8_t *row,
                  const uint8_t *other,size_t x,size_t width,uint16_t *dst)
{
    const size_t i=x&~size_t(1);
    const size_t j=(x&1) ? (i+2<width ? i+2:i) : (i ? i-2:i);
    auto chroma=[&](size_t c) {
        const int v=9*row[i+c]+3*row[j+c]+3*other[i+c]+other[j+c];
        return ((v+8)>>4)*4-512;
    };
    emitPixel(t,luma[x],chroma(0),chroma(1),dst+4*x);
}

inline void pairPixel(const Transform &t,const uint8_t *luma0,const uint8_t *luma1,
                      const uint8_t *row,const uint8_t *other0,const uint8_t *other1,
                      size_t x,size_t width,uint16_t *dst0,uint16_t *dst1)
{
    const size_t i=x&~size_t(1);
    const size_t j=(x&1) ? (i+2<width ? i+2:i) : (i ? i-2:i);
    const int curCb=3*(3*row[i]+row[j]), curCr=3*(3*row[i+1]+row[j+1]);
    auto emit=[&](const uint8_t *luma,const uint8_t *other,uint16_t *dst) {
        const int cb=(((curCb+3*other[i]+other[j])+8)>>4)*4-512;
        const int cr=(((curCr+3*other[i+1]+other[j+1])+8)>>4)*4-512;
        const int y=luma[x];
        const int base=t.full ? 256*((y*32768+127)/255) : 9576*(4*y-64);
        for (unsigned c=0;c<3;++c) {
            const int v=base+cb*t.cb[c]+cr*t.cr[c]+2048;
            dst[4*x+c]=binary16(v<=0 ? 0u : v>=(2048<<12) ? 2048u : unsigned(v)>>12);
        }
        dst[4*x+3]=0x3c00;
    };
    emit(luma0,other0,dst0);
    emit(luma1,other1,dst1);
}

#if defined(__aarch64__) && defined(__ARM_NEON)
inline void emitEightColors(const Transform &t,const uint8_t *y,const uint16x8_t cbCodes,
                            const uint16x8_t crCodes,uint16_t *dst)
{
    auto center=[](uint16x8_t p) {
        return vsubq_s16(vreinterpretq_s16_u16(vshlq_n_u16(p,2)),vdupq_n_s16(512));
    };
    const auto cb=center(cbCodes),cr=center(crCodes);
    const auto codes=vmovl_u8(vld1_u8(y));
    int32x4_t lo,hi;
    if (t.full) {
        // round(y*32768/255) == 128*y + ceil(y/2) for all 8-bit codes.
        const auto u=vaddq_u16(vshlq_n_u16(codes,7),vrshrq_n_u16(codes,1));
        lo=vreinterpretq_s32_u32(vshll_n_u16(vget_low_u16(u),8));
        hi=vreinterpretq_s32_u32(vshll_n_u16(vget_high_u16(u),8));
    } else {
        const auto v=vsubq_s16(vreinterpretq_s16_u16(vshlq_n_u16(codes,2)),vdupq_n_s16(64));
        lo=vmull_n_s16(vget_low_s16(v),9576);
        hi=vmull_n_s16(vget_high_s16(v),9576);
    }
    const auto maxLevel=vdup_n_u16(2048);
    uint16x8x4_t result{};
    for (unsigned c=0;c<3;++c) {
        const auto a=vmlal_n_s16(vmlal_n_s16(lo,vget_low_s16(cb),t.cb[c]),vget_low_s16(cr),t.cr[c]);
        const auto b=vmlal_n_s16(vmlal_n_s16(hi,vget_high_s16(cb),t.cb[c]),vget_high_s16(cr),t.cr[c]);
        auto half=[maxLevel](int32x4_t z) {
            const auto u=vmin_u16(vqrshrun_n_s32(z,12),maxLevel);
            return vreinterpret_u16_f16(vcvt_f16_f32(vcvtq_n_f32_u32(vmovl_u16(u),11)));
        };
        result.val[c]=vcombine_u16(half(a),half(b));
    }
    result.val[3]=vdupq_n_u16(0x3c00);
    vst4q_u16(dst,result);
}

inline void emitEight(const Transform &t,const uint8_t *y,const uint16x8_t cur3L,const uint16x8_t cur3R,
                      const uint8_t *other,uint16_t *dst)
{
    const auto oMid=vmulq_n_u16(vmovl_u8(vld1_u8(other)),3);
    const auto oL=vaddq_u16(oMid,vmovl_u8(vld1_u8(other-2)));
    const auto oR=vaddq_u16(oMid,vmovl_u8(vld1_u8(other+2)));
    const auto left=vrshrq_n_u16(vaddq_u16(cur3L,oL),4);
    const auto right=vrshrq_n_u16(vaddq_u16(cur3R,oR),4);
    const auto pairs=vzipq_u16(left,right);
    const auto values=vuzpq_u32(vreinterpretq_u32_u16(pairs.val[0]),vreinterpretq_u32_u16(pairs.val[1]));
    emitEightColors(t,y,vreinterpretq_u16_u32(values.val[0]),vreinterpretq_u16_u32(values.val[1]),dst);
}

inline void eight(const Transform &t,const uint8_t *y,const uint8_t *uv,const uint8_t *other,uint16_t *dst)
{
    const auto cMid=vmulq_n_u16(vmovl_u8(vld1_u8(uv)),3);
    const auto c3L=vmulq_n_u16(vaddq_u16(cMid,vmovl_u8(vld1_u8(uv-2))),3);
    const auto c3R=vmulq_n_u16(vaddq_u16(cMid,vmovl_u8(vld1_u8(uv+2))),3);
    emitEight(t,y,c3L,c3R,other,dst);
}

inline void pairEight(const Transform &t,const uint8_t *y0,const uint8_t *y1,const uint8_t *uv,
                      const uint8_t *other0,const uint8_t *other1,uint16_t *dst0,uint16_t *dst1)
{
    const auto cMid=vmulq_n_u16(vmovl_u8(vld1_u8(uv)),3);
    const auto c3L=vmulq_n_u16(vaddq_u16(cMid,vmovl_u8(vld1_u8(uv-2))),3);
    const auto c3R=vmulq_n_u16(vaddq_u16(cMid,vmovl_u8(vld1_u8(uv+2))),3);
    emitEight(t,y0,c3L,c3R,other0,dst0);
    emitEight(t,y1,c3L,c3R,other1,dst1);
}
#endif

// The lease has already validated both plane ranges and the staging extent.
// Call only under one IOSurface read lock. Center-sited chroma is reconstructed
// and rounded before matrix conversion, clipping and any texture filtering.
inline void convertRows(const Transform &t,const uint8_t *luma,size_t yPitch,const uint8_t *uv,size_t uvPitch,
                        size_t width,size_t height,uint8_t *pixels,size_t pitch,size_t first,size_t end)
{
    const size_t chromaRows=chromaExtent(height);
    auto convertSingle=[&](size_t y) {
        const size_t r=y>>1;
        const size_t neighbor=(y&1) ? (r+1<chromaRows ? r+1:r) : (r ? r-1:r);
        auto *dst=reinterpret_cast<uint16_t *>(pixels+y*pitch);
        const auto *line=luma+y*yPitch,*row=uv+r*uvPitch,*other=uv+neighbor*uvPitch;
        size_t x=0;
#if defined(__aarch64__) && defined(__ARM_NEON)
        for (;x<2 && x<width;++x) pixel(t,line,row,other,x,width,dst);
        for (;x+10<=width;x+=8) eight(t,line+x,row+x,other+x,dst+4*x);
#endif
        for (;x<width;++x) pixel(t,line,row,other,x,width,dst);
    };
    size_t y=first;
    if (y<end && (y&1)) convertSingle(y++);
    for (;y+1<end;y+=2) {
        const size_t r=y>>1;
        const size_t up=r ? r-1:r;
        const size_t dn=r+1<chromaRows ? r+1:r;
        auto *dst0=reinterpret_cast<uint16_t *>(pixels+y*pitch);
        auto *dst1=reinterpret_cast<uint16_t *>(pixels+(y+1)*pitch);
        const auto *line0=luma+y*yPitch,*line1=line0+yPitch;
        const auto *row=uv+r*uvPitch,*other0=uv+up*uvPitch,*other1=uv+dn*uvPitch;
        size_t x=0;
#if defined(__aarch64__) && defined(__ARM_NEON)
        for (;x<2 && x<width;++x) pairPixel(t,line0,line1,row,other0,other1,x,width,dst0,dst1);
        for (;x+10<=width;x+=8) pairEight(t,line0+x,line1+x,row+x,other0+x,other1+x,dst0+4*x,dst1+4*x);
#endif
        for (;x<width;++x) pairPixel(t,line0,line1,row,other0,other1,x,width,dst0,dst1);
    }
    if (y<end) convertSingle(y);
}

// 4:4:4 supplies one pair of chroma codes per luma pixel.
inline void convertRows444(const Transform &t,const uint8_t *luma,size_t yPitch,const uint8_t *uv,size_t uvPitch,
                           size_t width,uint8_t *pixels,size_t pitch,size_t first,size_t end)
{
    for (size_t y=first;y<end;++y) {
        const auto *line=luma+y*yPitch,*row=uv+y*uvPitch;
        auto *dst=reinterpret_cast<uint16_t *>(pixels+y*pitch);
        size_t x=0;
#if defined(__aarch64__) && defined(__ARM_NEON)
        for (;x+8<=width;x+=8) {
            const auto chroma=vld2_u8(row+2*x);
            emitEightColors(t,line+x,vmovl_u8(chroma.val[0]),vmovl_u8(chroma.val[1]),dst+4*x);
        }
#endif
        for (;x<width;++x)
            emitPixel(t,line[x],4*row[2*x]-512,4*row[2*x+1]-512,dst+4*x);
    }
}

// One synchronous operation inside the caller's existing read lock. Split
// destination rows only. The chroma tap above/below each stripe must still
// see the original full plane, including when a stripe starts on an odd row.
inline unsigned convert(const Transform &t,const uint8_t *luma,size_t yPitch,const uint8_t *uv,size_t uvPitch,
                        size_t width,size_t height,uint8_t *pixels,size_t pitch,bool fullChroma=false)
{
    auto rows=[&](size_t first,size_t end) {
        if (fullChroma)
            convertRows444(t,luma,yPitch,uv,uvPitch,width,pixels,pitch,first,end);
        else
            convertRows(t,luma,yPitch,uv,uvPitch,width,height,pixels,pitch,first,end);
    };
#if defined(__APPLE__)
    // Avoid dispatch on small planes and bound worker participation on
    // the submit path. The validated extent already fits in size_t.
    if (height>=4 && width*height>=1024*1024) {
        const unsigned parts=width*height>=2*1024*1024 ? 4 : 2;
        auto stripe=[&](size_t part) {
            rows(height*part/parts,height*(part+1)/parts);
        };
        dispatch_apply_f(parts,DISPATCH_APPLY_AUTO,&stripe,[](void *ctx,size_t i) {
            (*static_cast<decltype(stripe) *>(ctx))(i);
        });
        return parts;
    }
#endif
    rows(0,height);
    return 1;
}
} // namespace xmetal::driver::video420
