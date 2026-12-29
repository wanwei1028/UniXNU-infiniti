// SPDX-License-Identifier: BSD-2-Clause-Patent
// Use -DXMETAL_APPLE_REFERENCE=1 for numerical checks on Apple Metal.
// The A840 transport inspects native launches without evaluating any graph.
#import <Metal/Metal.h>
#include "../NativeAdrenoFlexABI.hpp"
#include "../System/Metal4MLProgram.hpp"
#include <array>
#include <cmath>
#include <cstdio>
#include <cstdlib>

#if XMETAL_APPLE_REFERENCE
#define CHECK(x) do { if (!(x)) { std::fprintf(stderr,"%d: %s\n",__LINE__,#x); std::abort(); } } while (0)
#else
#import "../RecordedWork.hpp"
#import "../xMetal4.h"
#include "HostChannel.hpp"
#include "A840Compute.hpp"
using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (MLTests)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end
#endif

namespace {
using namespace xmetal::ml;

void checkBroadcast()
{
    for (unsigned rank=1;rank<=8;++rank) {
        Value a,b,out;
        unsigned bits=0;
        for (unsigned i=0;i<rank;++i) {
            const auto n=i+2;
            a.dims.push_back(i%2 ? 1u : n);
            b.dims.push_back(i%2 ? n : 1u);
            out.dims.push_back(n);
            bits|=1u<<((i%2)*8+rank-i-1);
        }
        CHECK(graph::elementwise(a,b,out) && out.params.flags==bits && out.params.rows==rank);
        for (unsigned i=0;i<rank;++i) CHECK(out.params.axes[i]==rank+1-i);
        ++out.dims[0];
        CHECK(!graph::elementwise(a,b,out));
        --out.dims[0];
        b.dims[0]=3;
        CHECK(!graph::elementwise(a,b,out));
        b.dims[0]=1;
        out.dims.insert(out.dims.begin(),1);
        CHECK(!graph::elementwise(a,b,out));
    }
    Value a,b,c;
    a.dims={2,1,3};
    b.dims={4,1};
    c.dims={2,4,3};
    CHECK(graph::elementwise(b,a,c) && c.params.flags==0x502);
    b.dims={3};
    c.dims=a.dims;
    CHECK(graph::elementwise(a,b,c) && !c.params.rows);
    b.dims={0};
    CHECK(!graph::elementwise(a,b,c));
}

void checkReduction()
{
    unsigned tested=0;
    for (unsigned rank=1;rank<=8;++rank) for (unsigned mask=1;mask<(1u<<rank);++mask) {
        Value a,axes,out;
        a.bits=out.bits=16;
        axes.op=Value::Constant;
        axes.axisConstant=true;
        axes.bits=32;
        a.elements=out.elements=1;
        unsigned first=rank,last=0,num=0,step=1;
        for (unsigned k=0;k<rank;++k) {
            const auto extent=k+2;
            const bool reduce=mask&(1u<<k);
            a.dims.insert(a.dims.begin(),extent);
            out.dims.insert(out.dims.begin(),reduce ? 1u : extent);
            if (reduce) {
                if (first==rank) {first=k;step=a.elements;}
                last=k;
                int32_t axis=(k&1) ? -int32_t(k)-1 : int32_t(rank-1-k);
                axes.data.resize((num+1)*4);
                std::memcpy(axes.data.data()+num*4,&axis,4);
                ++num;
            } else out.elements*=extent;
            a.elements*=extent;
        }
        axes.elements=num;
        axes.dims={num};
        CHECK(graph::reduction(a,axes,out));
        auto &p=out.params;
        CHECK(p.flags==mask && p.rows==rank && p.inner*out.elements==a.elements);
        CHECK(p.columns==(num==last-first+1 ? step : 0));
        for (unsigned k=0;k<rank;++k) CHECK(p.axes[k]==k+2);
        axes.axisConstant=false;
        CHECK(!graph::reduction(a,axes,out));
        axes.axisConstant=true;
        ++out.elements;
        CHECK(!graph::reduction(a,axes,out));
        --out.elements;
        axes.data.pop_back();
        CHECK(!graph::reduction(a,axes,out));
        ++tested;
    }
    CHECK(tested==502);
    std::puts("PASS 502 static reduction masks, ranks 1 through 8, signed axes, strides and malformed inputs");
}

Value makeVal(std::vector<uint32_t> dims,uint32_t bits=32,Value::Op op=Value::Input)
{
    Value v{};
    v.op=op;
    v.dims=std::move(dims);
    v.bits=bits;
    v.elements=1;
    for (auto d:v.dims) v.elements*=d;
    return v;
}

void checkNewOps()
{
    for (uint32_t bits:{16u,32u}) {
        auto x=makeVal({2,3,4},bits),out=makeVal({2,3,4},bits);
        CHECK(graph::softmax(x,1,out) && out.params.operation==Value::Softmax && out.params.rows==3 && out.params.columns==4);
        CHECK(graph::softmax(x,-1,out) && out.params.rows==4 && out.params.columns==1);
        CHECK(!graph::softmax(x,3,out) && !graph::softmax(x,-4,out));
        auto badShape=makeVal({2,4,3},bits),badBits=makeVal({2,3,4},bits==16?32u:16u);
        CHECK(!graph::softmax(x,1,badShape) && !graph::softmax(x,1,badBits));

        CHECK(graph::gelu(x,false,out) && out.params.operation==Value::Gelu && out.params.flags==0);
        CHECK(graph::gelu(x,true,out) && out.params.flags==1);
        CHECK(!graph::gelu(x,false,badShape) && !graph::gelu(x,false,badBits));

        CHECK(graph::layerNorm(x,1,1,1e-5f,out) && out.params.operation==Value::LayerNorm &&
              out.params.rows==3 && out.params.columns==4 && out.params.axes[0]==graph::floatBits(1e-5f));
        CHECK(graph::layerNorm(x,-2,-1,1e-3f,out) && out.params.rows==12 && out.params.columns==1);
        CHECK(!graph::layerNorm(x,2,1,1e-5f,out) && !graph::layerNorm(x,0,0,-1e-5f,out) &&
              !graph::layerNorm(x,0,0,NAN,out) && !graph::layerNorm(x,0,0,INFINITY,out));

        auto tOut=makeVal({4,2,3},bits);
        CHECK(graph::transpose(x,{2,0,1},tOut) && tOut.params.operation==Value::Transpose && tOut.params.rows==3);
        CHECK(!graph::transpose(x,{2,0,0},tOut) && !graph::transpose(x,{3,0,1},tOut) &&
              !graph::transpose(x,{0,1},tOut) && !graph::transpose(x,{0,1,2},tOut));
        auto x8=makeVal({1,2,1,2,1,2,1,2},bits),t8=makeVal({2,2,2,2,1,1,1,1},bits);
        CHECK(graph::transpose(x8,{7,5,3,1,6,4,2,0},t8));

        auto rOut=makeVal({4,6},bits),rBad=makeVal({4,5},bits);
        CHECK(graph::reshape(x,rOut) && rOut.params.operation==Value::Reshape);
        CHECK(!graph::reshape(x,rBad) && !graph::reshape(x,badBits));

        auto b=makeVal({2,2,4},bits),cOut=makeVal({2,5,4},bits),cBad=makeVal({2,6,4},bits),bBad=makeVal({2,2,3},bits);
        CHECK(graph::concat(x,b,1,cOut) && cOut.params.rows==3 && cOut.params.columns==2 && cOut.params.inner==4);
        CHECK(graph::concat(x,b,-2,cOut) && !graph::concat(x,b,1,cBad) && !graph::concat(x,bBad,1,cOut) &&
              !graph::concat(x,b,3,cOut));

        auto s1=makeVal({10},bits),s1Out=makeVal({5},bits);
        CHECK(graph::slice(s1,{2},{5},s1Out) && s1Out.params.flags==1 && s1Out.params.axes[0]==2);
        CHECK(!graph::slice(s1,{-1},{5},s1Out) && !graph::slice(s1,{6},{5},s1Out));
        auto s3Out=makeVal({2,2,3},bits);
        CHECK(graph::slice(x,{0,1,1},{2,2,3},s3Out) && s3Out.params.flags==0);
        CHECK(!graph::slice(x,{0,2,1},{2,2,3},s3Out) && !graph::slice(x,{0,1},{2,2},s3Out));
        auto x5=makeVal({2,3,2,3,2},bits),s5Out=makeVal({1,2,2,2,1},bits);
        CHECK(graph::slice(x5,{1,1,0,1,1},{1,2,2,2,1},s5Out) && s5Out.params.flags==2);
        auto big5=makeVal({1024,1,1,1,1},bits),big5Out=makeVal({1,1,1,1,1},bits);
        CHECK(!graph::slice(big5,{0,0,0,0,0},{1,1,1,1,1},big5Out));

        auto p1Out=makeVal({14},bits);
        CHECK(graph::pad(s1,{1},{3},-2.5f,p1Out) && p1Out.params.flags==1 &&
              p1Out.params.columns==graph::floatBits(-2.5f));
        CHECK(!graph::pad(s1,{1},{2},0.f,p1Out) && !graph::pad(s1,{1},{3},NAN,p1Out));
        auto p3Out=makeVal({2,5,7},bits);
        CHECK(graph::pad(x,{0,1,2},{0,1,1},0.f,p3Out) && p3Out.params.flags==0);
        auto p5Out=makeVal({3,3,4,3,2},bits);
        CHECK(graph::pad(x5,{1,0,1,0,0},{0,0,1,0,0},3.f,p5Out) && p5Out.params.flags==2);
        CHECK(!graph::pad(big5,{0,0,0,0,0},{0,0,0,0,0},0.f,big5Out));

        auto mA=makeVal({2,1,2,3},bits),mB=makeVal({1,3,3,4},bits),mO=makeVal({2,3,2,4},bits);
        CHECK(graph::matmul(mA,mB,false,false,mO) && mO.params.axes[0]==6 && mO.params.axes[1]==2 &&
              mO.params.flags==0x1200u);
        auto mAT=makeVal({2,1,3,2},bits),mBT=makeVal({1,3,4,3},bits);
        CHECK(graph::matmul(mAT,mBT,true,true,mO) && mO.params.flags==0x1203u);
        auto m3=makeVal({2,2,3},bits),m2=makeVal({3,4},bits),m3O=makeVal({2,2,4},bits);
        CHECK(graph::matmul(m3,m2,false,false,m3O) && m3O.params.axes[0]==2 && m3O.params.axes[1]==1);
        auto mBad=makeVal({2,4,2,4},bits),m5=makeVal({1,1,1,2,3},bits),m5O=makeVal({1,1,1,2,4},bits);
        CHECK(!graph::matmul(mA,mB,false,false,mBad) && !graph::matmul(m5,m2,false,false,m5O));
        auto m1=makeVal({3},bits),m1O=makeVal({4},bits);
        CHECK(!graph::matmul(m1,m2,false,false,m1O));

        auto cx=makeVal({1,4,5,6},bits),cw=makeVal({6,2,3,3},bits),co=makeVal({1,6,5,6},bits);
        graph::Window2D cfg{};
        cfg.padTop=cfg.padBottom=cfg.padLeft=cfg.padRight=1;
        cfg.groups=2;
        CHECK(graph::conv2d(cx,cw,cfg,co) && co.params.operation==Value::Conv2D && co.params.flags==2);
        auto cwBad=makeVal({6,4,3,3},bits),coBad=makeVal({1,6,4,6},bits);
        CHECK(!graph::conv2d(cx,cwBad,cfg,co) && !graph::conv2d(cx,cw,cfg,coBad));
        cfg.strideH=0;
        CHECK(!graph::conv2d(cx,cw,cfg,co));
        cfg.strideH=1; cfg.groups=3;
        CHECK(!graph::conv2d(cx,cw,cfg,co));

        graph::Window2D pcfg{};
        pcfg.strideH=pcfg.strideW=2;
        auto po=makeVal({1,4,2,3},bits);
        CHECK(graph::pool2d(cx,2,2,pcfg,false,po) && po.params.operation==Value::MaxPool2D);
        pcfg.countIncludePad=true;
        CHECK(graph::pool2d(cx,2,2,pcfg,true,po) && po.params.operation==Value::AvgPool2D && po.params.flags==1);
        CHECK(!graph::pool2d(cx,0,2,pcfg,true,po) && !graph::pool2d(cx,2,2,pcfg,false,co));
    }
    std::puts("PASS 12 new ML operator graph checks (FP16/FP32, shapes, axes, bounds and rejections)");
}

Program parse(NSURL *package)
{
    auto read=[&](NSString *file) {
        auto dir=[package URLByAppendingPathComponent:@"library.mpsgraphpackage" isDirectory:YES];
        auto data=[NSData dataWithContentsOfURL:[dir URLByAppendingPathComponent:file]];
        CHECK(data.length);
        auto p=static_cast<const uint8_t *>(data.bytes);
        return std::vector<uint8_t>(p,p+data.length);
    };
    auto fb=read(@"reflection.fb"),graph=read(@"original_model_0.mpsgraph");
    Reflection r;
    CHECK(reflect(fb.data(),fb.size(),r) && r.name=="main");
    Program plan;
    CHECK(decode(graph.data(),graph.size(),r,plan));
    CHECK(plan.outputs.size()==r.outputs.size());
    CHECK(!decode(graph.data(),graph.size()/2,r,plan));
    graph[0]^=1;
    CHECK(!decode(graph.data(),graph.size(),r,plan));
    graph[0]^=1;
    auto wrong=r;
    ++wrong.inputs.at(0).shape.at(0);
    CHECK(!decode(graph.data(),graph.size(),wrong,plan));

    if (r.outputs.size()==6) {
        CHECK(r.inputs.size()==1 && plan.values.size()==10);
        graph::Decoder decoder;
        CHECK(decoder.directory({graph.data(),graph.size()}));
        bool checkedAxes=false,checkedProperty=false;
        for (auto attr:decoder.attrs) {
            if (attr.number()!=18) continue;
            attr.number();
            auto data=attr.blob();
            if (!attr.done() || data.n!=8) continue;
            CHECK(!checkedAxes && data.is({0,0,0,0,2,0,0,0}));
            checkedAxes=true;
            // Duplicate, output-incompatible, positive and negative out-of-range axes.
            for (int32_t second:{0,1,3,-4,-1}) {
                auto edited=graph;
                std::memcpy(edited.data()+(data.p-graph.data())+4,&second,4);
                Program result=plan;
                CHECK(decode(edited.data(),edited.size(),r,result)==(second==-1));
                CHECK(result.values.size()==10 && result.values.back().params.flags==5);
            }
        }
        for (auto prop:decoder.props) if (prop.is({11})) {
            auto edited=graph;
            edited[prop.p-graph.data()]=13;
            Program result=plan;
            CHECK(!decode(edited.data(),edited.size(),r,result) && result.values.size()==10);
            checkedProperty=true;
        }
        CHECK(checkedAxes && checkedProperty);
    }
    if (r.outputs.size()==7) {
        CHECK(r.inputs.size()==1 && plan.values.size()==12 && plan.values[9].op==Value::Absolute &&
              plan.values[10].op==Value::ReciprocalSquareRoot && plan.values[10].x==9);
        graph::Decoder decoder;
        CHECK(decoder.directory({graph.data(),graph.size()}));
        bool checked=false;
        for (auto prop:decoder.props) if (prop.is({11,1})) {
            auto edited=graph;
            edited[prop.p-graph.data()+1]=3;
            CHECK(!decode(edited.data(),edited.size(),r,plan) && plan.values.size()==12);
            checked=true;
        }
        CHECK(checked);
        for (const char *old:{"tanh","sigmoid","reciprocal_square_root","reduction_prod"}) {
            auto edited=graph;
            auto pos=std::search(edited.begin(),edited.end(),old,old+std::strlen(old)+1);
            CHECK(pos!=edited.end());
            *pos='?';
            CHECK(!decode(edited.data(),edited.size(),r,plan) && plan.values.size()==12);
        }
    }
    if (r.outputs.size()==13) {
        CHECK(r.inputs.size()==2 && plan.values.size()==15);
        // A well-formed name alone is insufficient. Keep the original
        // operand list and substitute an operation of the wrong arity.
        for (auto name:{"square","divide","bogus!"}) {
            auto corrupted=graph;
            const char *old=!std::strcmp(name,"divide") ? "square" : "divide";
            auto pos=std::search(corrupted.begin(),corrupted.end(),old,old+7);
            CHECK(pos!=corrupted.end());
            std::memcpy(&*pos,name,6);
            CHECK(!decode(corrupted.data(),corrupted.size(),r,plan) && plan.values.size()==15);
        }
    }
    for (size_t n=0;n<fb.size();++n) CHECK(!reflect(fb.data(),n,wrong));
    auto reject=[&](size_t at,uint32_t value) {
        auto bytes=fb;
        CHECK(at+4<=bytes.size());
        for (unsigned j=0;j<4;++j) bytes[at+j]=uint8_t(value>>(j*8));
        CHECK(!reflect(bytes.data(),bytes.size(),wrong) && wrong.inputs[0].shape[0]==r.inputs[0].shape[0]+1);
    };
    reject(0,UINT32_MAX);
    reject(4,0x80000000);
    reject(8,2);
    if (r.inputs.size()==1 && r.outputs.size()==1) {
        // Tiny, version 1. Exercise the static tensor fields and shared vtable.
        CHECK(fb.size()==212);
        reject(68,32);
        reject(84,UINT32_MAX);
        reject(88,0x4180a0ed);
        reject(112,9);
        reject(116,0x20000020);
        reject(120,1);
        reject(128,UINT32_MAX);
        reject(196,0);
    }
    return plan;
}

MTLTensorExtents *extents(const std::vector<NSInteger> &v)
{
    return [[MTLTensorExtents alloc] initWithRank:v.size() values:v.data()];
}

struct Binding {
    id<MTLTensor> tensor;
    MTLTensorExtents *origin,*strides;
    std::string name;
    size_t count=1;
    bool input,half;

    Binding(id<MTLDevice> d,const Tensor &t,bool input):name(t.name),input(input),half(t.bits==16)
    {
        // File shapes start with the outermost dimension. Metal uses the
        // innermost dimension first, including the CPU access strides.
        std::vector<NSInteger> dims(t.shape.rbegin(),t.shape.rend()),steps;
        for (auto n:dims) {steps.push_back(NSInteger(count));count*=n;}
        CHECK(count && count<=24);
        origin=extents(std::vector<NSInteger>(dims.size()));
        strides=extents(steps);
        auto desc=[MTLTensorDescriptor new];
        desc.dimensions=extents(dims);
        desc.dataType=half ? MTLTensorDataTypeFloat16 : MTLTensorDataTypeFloat32;
        desc.resourceOptions=MTLResourceStorageModeShared;
        desc.usage=MTLTensorUsageMachineLearning;
        NSError *error=nil;
        tensor=[d newTensorWithDescriptor:desc error:&error];
        CHECK(tensor && !error && tensor.gpuResourceID._impl && tensor.dataType==desc.dataType &&
              tensor.usage==desc.usage && !tensor.strides && tensor.storageMode==MTLStorageModeShared);
    }

    using Values=std::array<float,24>;
    static Values grid(bool right,bool alternate)
    {
        Values result=right ? Values{1,0.25f,4,16} : Values{-3.25f,-2.5f,-1.5f,1.5f,2.5f,3.75f};
        if (alternate) std::reverse(result.begin(),result.begin()+(right ? 4 : 6));
        return result;
    }
    static Values samples(bool alternate)
    {
        Values result{};
        for (size_t i=0;i<result.size();++i) result[i]=float(i+1)/8.f;
        if (alternate) std::reverse(result.begin(),result.end());
        return result;
    }
    static Values features(bool alternate)
    {
        Values result={-8,-4,-2,-1,-0.75f,-0.5f,-0.25f,-0.125f,
                       -0.0625f,-0.03125f,0.0625f,0.125f,0.25f,0.5f,0.75f,1,
                       1.25f,1.5f,2,3,4,-6,6,8};
        if (alternate) std::reverse(result.begin(),result.end());
        return result;
    }
    void upload(bool alternate) const
    {
        Values values{};
        if (name=="x") values=alternate ? Values{4,-1,2,-3} : Values{1,2,3,4};
        else if (name=="addLeft") values={1,-2,3,4,-5,6};
        else if (name=="addRight") values={2,3,-4};
        else if (name=="gridLeft" || name=="gridRight") values=grid(name=="gridRight",alternate);
        else if (name=="samples") values=samples(alternate);
        else if (name=="features") values=features(alternate);
        else { CHECK(!input); values.fill(-99); }
        std::array<_Float16,24> narrow;
        std::copy_n(values.begin(),count,narrow.begin());
        [tensor replaceSliceOrigin:origin sliceDimensions:tensor.dimensions
                         withBytes:half ? (void *)narrow.data() : (void *)values.data() strides:strides];
    }

    void verify(id<MTLTensorBinding> b,NSUInteger index) const
    {
        CHECK(b.type==MTLBindingTypeTensor && b.index==index && b.isUsed && !b.isArgument);
        CHECK([b.name isEqualToString:@(name.c_str())] && b.tensorDataType==tensor.dataType);
        CHECK(b.access==(input ? MTLBindingAccessReadOnly : MTLBindingAccessWriteOnly));
        CHECK(b.indexType==MTLDataTypeUInt && b.dimensions.rank==tensor.dimensions.rank);
        for (NSUInteger i=0;i<b.dimensions.rank;++i)
            CHECK([b.dimensions extentAtDimensionIndex:i]==[tensor.dimensions extentAtDimensionIndex:i]);
    }

#if XMETAL_APPLE_REFERENCE
    static uint32_t representation(float value,bool half)
    {
        if (half) {
            uint16_t word;
            const _Float16 rounded=value;
            std::memcpy(&word,&rounded,sizeof(word));
            return word;
        }
        uint32_t word;
        std::memcpy(&word,&value,sizeof(word));
        return word;
    }
    bool approximate() const
    {
        return name=="exponential" || name=="naturalLog" || name=="hyperbolic" ||
               name=="logistic" || name=="inverseRoot" || name=="reciprocal";
    }
    bool matches(float actual,float expected,unsigned *worst=nullptr) const
    {
        if (!approximate()) return actual==expected;
        if (!std::isfinite(actual) || !std::isfinite(expected)) return false;
        if (actual==expected) return true;
        if (std::signbit(actual)!=std::signbit(expected)) return false;
        // Compare adjacent representable values at the requested precision,
        // including small logarithms. All previous checks stay bit-exact.
        const auto a=representation(actual,half),b=representation(expected,half);
        const auto ulps=std::max(a,b)-std::min(a,b);
        if (worst) *worst=std::max(*worst,ulps);
        // Apple's F32 tanh loses up to 15 ULP at |x|=1/16. Bound the
        // absolute difference as well. The shader gets an independent
        // tighter check against the CPU below.
        if (!half && name=="hyperbolic") return ulps<=16 && std::abs(actual-expected)<=1e-7f;
        return ulps<=(half ? 1u : 4u);
    }
    void verifyOutput(bool alternate) const
    {
        Values output{},expected{};
        std::array<_Float16,24> narrow{};
        [tensor getBytes:half ? (void *)narrow.data() : (void *)output.data() strides:strides
         fromSliceOrigin:origin sliceDimensions:tensor.dimensions];
        if (half) std::copy_n(narrow.begin(),count,output.begin());
        if (name=="result") expected=alternate ? Values{0,9} : Values{31,23};
        else if (name=="third") expected={3,1,-1,6,-2,2};
        else if (name=="fourth") expected={2,-6,-12,8,-15,-24};
        else if (name=="minimumRow" || name=="maximumWindow" || name=="productChannel" ||
                 name=="hyperbolic" || name=="logistic" || name=="inverseRoot" || name=="reciprocal") {
            const auto data=features(alternate);
            expected.fill(name=="minimumRow" ? INFINITY : name=="maximumWindow" ? -INFINITY : 1.f);
            for (size_t i=0;i<data.size();++i) {
                const auto v=data[i];
                const auto row=(i/12)*4+i%4,window=(i/4)%3;
                if (name=="minimumRow") expected[row]=std::min(expected[row],v);
                else if (name=="maximumWindow") expected[window]=std::max(expected[window],v);
                else if (name=="productChannel") expected[i/4]*=v;
                else if (name=="hyperbolic") expected[i]=std::tanh(v);
                else if (name=="logistic") expected[i]=1.f/(1.f+std::exp(-v));
                else if (name=="inverseRoot") expected[i]=1.f/std::sqrt(std::abs(v));
                else expected[i]=1.f/v;
            }
        }
        else if (name=="exponential" || name=="naturalLog" || name=="rowSum" ||
                 name=="channelMean" || name=="windowSum" || name=="windowMean") {
            const auto data=samples(alternate);
            for (size_t i=0;i<data.size();++i) {
                const float value=data[i];
                if (name=="exponential") expected[i]=std::exp(value);
                else if (name=="naturalLog") expected[i]=std::log(value);
                else if (name=="rowSum") expected[(i/12)*4+i%4]+=value;
                else if (name=="channelMean") expected[i/4]+=value/4;
                else expected[(i/4)%3]+=value/(name=="windowMean" ? 8 : 1);
            }
        }
        else {
            const auto a=grid(false,alternate),b=grid(true,alternate);
            for (size_t i=0;i<count;++i) {
                const float x=a[count==24 ? (i/12)*3+i%3 : i],y=b[(i/3)%4];
                if (name=="sumGrid") expected[i]=x+y;
                else if (name=="productGrid") expected[i]=x*y;
                else if (name=="differenceGrid") expected[i]=x-y;
                else if (name=="quotientGrid") expected[i]=x/y;
                else if (name=="maxGrid") expected[i]=std::max(x,y);
                else if (name=="minGrid") expected[i]=std::min(x,y);
                else if (name=="magnitude") expected[i]=std::abs(x);
                else if (name=="squared") expected[i]=x*x;
                else if (name=="root") expected[i]=std::sqrt(b[i]);
                else if (name=="lower") expected[i]=std::floor(x);
                else if (name=="upper") expected[i]=std::ceil(x);
                else if (name=="rounded") expected[i]=std::round(x);
                else { CHECK(name=="polarity"); expected[i]=x>0 ? 1.f : -1.f; }
            }
        }
        for (size_t i=0;i<count;++i) {
            const bool accepted=matches(output[i],expected[i]);
            if (!accepted) std::fprintf(stderr,"%s[%zu] got %g expected %g\n",
                                                    name.c_str(),i,output[i],expected[i]);
            CHECK(accepted);
        }
        std::printf("PASS Apple MTL4 %s %s",half ? "F16" : "F32",name.c_str());
        for (size_t i=0;i<count;++i) std::printf(" %g",output[i]);
        std::puts("");
    }
#endif
};

#if XMETAL_APPLE_REFERENCE
// Compare the actual xMetal shader against Apple's ML encoder on the same
// tensors. Keep each inactive lane's destination in a checked guard region.
struct Kernels {
    id<MTLComputePipelineState> pipelines[2];
    id<MTLCommandQueue> queue;
    void load(id<MTLDevice> device,NSURL *url)
    {
        NSError *error=nil;
        auto lib=[device newLibraryWithURL:url error:&error];
        CHECK(lib && !error);
        for (bool half:{false,true}) {
            auto f=[lib newFunctionWithName:half ? @"xmetal_network_f16" : @"xmetal_network_f32"];
            CHECK(f);
            pipelines[half]=[device newComputePipelineStateWithFunction:f error:&error];
            CHECK(pipelines[half] && !error);
        }
        queue=[device newCommandQueue];
        CHECK(queue);
    }
    void compare(const Program &graph,const std::vector<Binding> &items)
    {
        const auto &values=graph.values;
        auto cmd=[queue commandBuffer];
        std::vector<id<MTLBuffer>> buffers;
        constexpr size_t start=64,length=start+4*64+64;
        const auto bytes=[](id<MTLBuffer> b){return static_cast<uint8_t *>(b.contents);};
        unsigned launches=0;
        for (size_t i=0;i<values.size();++i) {
            auto &v=values[i];
            CHECK(v.elements>0 && v.elements<64);
            auto b=[queue.device newBufferWithLength:length options:MTLResourceStorageModeShared];
            CHECK(b && b.contents);
            buffers.push_back(b);
            std::memset(bytes(b),0xa5,length);
            if (v.op==Value::Input) {
                auto &input=items.at(i);
                [input.tensor getBytes:bytes(b)+start strides:input.strides fromSliceOrigin:input.origin
                       sliceDimensions:input.tensor.dimensions];
            } else if (v.op==Value::Constant) {
                CHECK(v.data.size()==v.bytes());
                std::memcpy(bytes(b)+start,v.data.data(),v.bytes());
            } else {
                const auto &p=v.params;
                auto e=[cmd computeCommandEncoder];
                [e setComputePipelineState:pipelines[v.bits==16]];
                [e setBuffer:buffers.at(v.x) offset:start atIndex:0];
                [e setBuffer:buffers.at(v.y) offset:start atIndex:1];
                [e setBuffer:b offset:start atIndex:2];
                [e setBytes:&p length:sizeof(p) atIndex:3];
                [e dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
                [e endEncoding];
                ++launches;
            }
        }
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted);
        for (size_t i=0;i<values.size();++i) {
            auto data=bytes(buffers[i]);
            auto guard=[](uint8_t b){return b==0xa5;};
            CHECK(std::all_of(data,data+start,guard));
            CHECK(std::all_of(data+start+values[i].bytes(),data+length,guard));
        }
        unsigned worst=0;
        for (size_t i=0;i<graph.outputs.size();++i) {
            auto &ref=items.at(graph.signature.inputs.size()+i);
            auto index=graph.outputs[i];
            std::array<uint8_t,64*4> actual{};
            [ref.tensor getBytes:actual.data() strides:ref.strides fromSliceOrigin:ref.origin
                 sliceDimensions:ref.tensor.dimensions];
            auto computed=bytes(buffers[index])+start;
            if (ref.approximate()) {
                auto get=[&](const uint8_t *src,size_t i) {
                    if (ref.half) {
                        _Float16 v;
                        std::memcpy(&v,src+i*sizeof(v),sizeof(v));
                        return float(v);
                    }
                    float v;
                    std::memcpy(&v,src+i*sizeof(v),sizeof(v));
                    return v;
                };
                for (size_t j=0;j<ref.count;++j) {
                    CHECK(ref.matches(get(computed,j),get(actual.data(),j),&worst));
                    if (ref.name=="hyperbolic" && !ref.half) {
                        float expected=std::tanh(get(bytes(buffers[0])+start,j));
                        auto a=Binding::representation(get(computed,j),false),b=Binding::representation(expected,false);
                        CHECK(std::max(a,b)-std::min(a,b)<=4);
                    }
                }
            } else CHECK(!std::memcmp(actual.data(),computed,values[index].bytes()));
        }
        if (items.size()==8) std::printf("PASS Apple GPU %s activations max %u ULP vs MTL4, exact min/max/product\n",
                                       items.front().half ? "F16" : "F32",worst);
        if (items.size()==7) std::printf("PASS Apple GPU %s exp/log max %u ULP vs MTL4, exact reductions\n",
                                       items.front().half ? "F16" : "F32",worst);
        std::printf("PASS Apple GPU learning.metal %u launches, MTL4 results and partial-group guards\n",launches);
    }

    void runOne(const Parameters &p,const std::vector<float> &x,const std::vector<float> &y,
                std::vector<float> &out,bool half)
    {
        const size_t bytes=half ? 2u : 4u,start=64;
        const size_t maxElems=std::max({x.size(),y.size(),size_t(p.count),size_t(1)});
        const size_t length=start+maxElems*4+64;
        auto make=[&](const std::vector<float> &src) {
            auto b=[queue.device newBufferWithLength:length options:MTLResourceStorageModeShared];
            CHECK(b && b.contents);
            auto raw=static_cast<uint8_t *>(b.contents);
            std::memset(raw,0xa5,length);
            if (!src.empty()) {
                if (half) {
                    std::vector<_Float16> h(src.size());
                    for (size_t i=0;i<src.size();++i) h[i]=_Float16(src[i]);
                    std::memcpy(raw+start,h.data(),src.size()*2);
                } else std::memcpy(raw+start,src.data(),src.size()*4);
            }
            return b;
        };
        auto bx=make(x),by=y.empty() ? bx : make(y),bz=make({});
        auto cmd=[queue commandBuffer];
        auto e=[cmd computeCommandEncoder];
        [e setComputePipelineState:pipelines[half]];
        [e setBuffer:bx offset:start atIndex:0];
        [e setBuffer:by offset:start atIndex:1];
        [e setBuffer:bz offset:start atIndex:2];
        [e setBytes:&p length:sizeof(p) atIndex:3];
        const uint32_t threads=64;
        [e dispatchThreadgroups:MTLSizeMake((p.count+threads-1)/threads,1,1)
          threadsPerThreadgroup:MTLSizeMake(threads,1,1)];
        [e endEncoding];
        [cmd commit];
        [cmd waitUntilCompleted];
        CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted);
        auto guard=[](uint8_t b){return b==0xa5;};
        auto raw=static_cast<const uint8_t *>(bz.contents);
        CHECK(std::all_of(raw,raw+start,guard));
        CHECK(std::all_of(raw+start+size_t(p.count)*bytes,raw+length,guard));
        out.resize(p.count);
        if (half) {
            std::vector<_Float16> h(p.count);
            std::memcpy(h.data(),raw+start,size_t(p.count)*2);
            for (size_t i=0;i<p.count;++i) out[i]=float(h[i]);
        } else std::memcpy(out.data(),raw+start,size_t(p.count)*4);
    }

    void checkClose(const char *op,const std::vector<float> &got,const std::vector<float> &ref,bool half)
    {
        CHECK(got.size()==ref.size());
        const float atol=half ? 2e-2f : 2e-5f,rtol=half ? 2e-2f : 2e-5f;
        for (size_t i=0;i<got.size();++i) {
            const float diff=std::abs(got[i]-ref[i]);
            const float tol=atol+rtol*std::abs(ref[i]);
            if (!std::isfinite(got[i]) || diff>tol) {
                std::fprintf(stderr,"FAIL %s %s[%zu] got %g expected %g (diff %g > %g)\n",
                             half?"F16":"F32",op,i,got[i],ref[i],diff,tol);
                std::abort();
            }
        }
    }

    void verifyNewOps()
    {
        for (bool half:{false,true}) {
            const uint32_t bits=half ? 16u : 32u;
            std::vector<float> got,ref;
            auto round=[&](float v){return half ? float(_Float16(v)) : v;};

            // softmax (including large-offset numerical stability)
            {
                std::vector<float> x(24);
                for (size_t i=0;i<24;++i) x[i]=round(float(int(i)-12)*0.5f);
                auto vx=makeVal({2,3,4},bits),vo=makeVal({2,3,4},bits);
                CHECK(graph::softmax(vx,1,vo));
                runOne(vo.params,x,{},got,half);
                ref.resize(24);
                for (size_t n=0;n<2;++n) for (size_t w=0;w<4;++w) {
                    float m=-INFINITY,s=0.f;
                    for (size_t c=0;c<3;++c) m=std::max(m,x[(n*3+c)*4+w]);
                    for (size_t c=0;c<3;++c) s+=std::exp(x[(n*3+c)*4+w]-m);
                    for (size_t c=0;c<3;++c) ref[(n*3+c)*4+w]=std::exp(x[(n*3+c)*4+w]-m)/s;
                }
                checkClose("softmax-axis1",got,ref,half);
                auto xs=x; for (auto &v:xs) v=round(v+(half?100.f:1000.f));
                CHECK(graph::softmax(vx,-1,vo));
                runOne(vo.params,xs,{},got,half);
                for (size_t r=0;r<6;++r) {
                    float m=-INFINITY,s=0.f;
                    for (size_t c=0;c<4;++c) m=std::max(m,xs[r*4+c]);
                    for (size_t c=0;c<4;++c) s+=std::exp(xs[r*4+c]-m);
                    for (size_t c=0;c<4;++c) ref[r*4+c]=std::exp(xs[r*4+c]-m)/s;
                }
                checkClose("softmax-shifted",got,ref,half);
            }

            // gelu exact & tanh
            {
                std::vector<float> x={-8,-4,-2,-1,-0.5f,-0.125f,0,0.125f,0.5f,1,2,3,4,6,8,-3};
                for (auto &v:x) v=round(v);
                auto vx=makeVal({16},bits),vo=makeVal({16},bits);
                for (bool approx:{false,true}) {
                    CHECK(graph::gelu(vx,approx,vo));
                    runOne(vo.params,x,{},got,half);
                    ref.resize(x.size());
                    for (size_t i=0;i<x.size();++i) {
                        const float v=x[i];
                        ref[i]=approx ? 0.5f*v*(1.f+std::tanh(0.7978845608f*(v+0.044715f*v*v*v)))
                                      : 0.5f*v*(1.f+std::erff(v*0.7071067812f));
                    }
                    checkClose(approx?"gelu-tanh":"gelu-exact",got,ref,half);
                }
            }

            // layer_norm (single axis, trailing axes, constant + affine lowering)
            {
                std::vector<float> x(24);
                for (size_t i=0;i<24;++i) x[i]=round(float(int(i%12)-5)*0.5f+(i>=12 ? (half?32.f:1000.f) : 0.f));
                auto vx=makeVal({2,3,4},bits),vo=makeVal({2,3,4},bits);
                const float eps=1e-5f;
                CHECK(graph::layerNorm(vx,1,2,eps,vo));
                runOne(vo.params,x,{},got,half);
                ref.resize(24);
                for (size_t n=0;n<2;++n) {
                    float mean=0.f,var=0.f;
                    for (size_t k=0;k<12;++k) mean+=x[n*12+k];
                    mean/=12.f;
                    for (size_t k=0;k<12;++k) { float d=x[n*12+k]-mean; var+=d*d; }
                    var/=12.f;
                    const float inv=1.f/std::sqrt(var+eps);
                    for (size_t k=0;k<12;++k) ref[n*12+k]=(x[n*12+k]-mean)*inv;
                }
                checkClose("layer_norm-trailing",got,ref,half);

                // Affine lowering: norm -> Multiply(gamma) -> Add(beta)
                std::vector<float> gamma={0.5f,1.5f,-1.f,2.f},beta={0.25f,-0.5f,1.f,-0.25f};
                auto vg=makeVal({4},bits),vs=makeVal({2,3,4},bits),vb=makeVal({2,3,4},bits);
                vs.params={24,24,4,Value::Multiply};
                CHECK(graph::elementwise(vo,vg,vs));
                std::vector<float> scaled;
                runOne(vs.params,got,gamma,scaled,half);
                vb.params={24,24,4,Value::Add};
                CHECK(graph::elementwise(vs,vg,vb));
                runOne(vb.params,scaled,beta,got,half);
                for (size_t i=0;i<24;++i) ref[i]=ref[i]*gamma[i%4]+beta[i%4];
                checkClose("layer_norm-affine",got,ref,half);
            }

            // transpose & reshape
            {
                std::vector<float> x(24);
                for (size_t i=0;i<24;++i) x[i]=float(i+1);
                auto vx=makeVal({2,3,4},bits),vt=makeVal({4,2,3},bits),vr=makeVal({4,6},bits);
                CHECK(graph::transpose(vx,{2,0,1},vt));
                runOne(vt.params,x,{},got,half);
                ref.resize(24);
                for (size_t a=0;a<2;++a) for (size_t b=0;b<3;++b) for (size_t c=0;c<4;++c)
                    ref[(c*2+a)*3+b]=x[(a*3+b)*4+c];
                checkClose("transpose-3d",got,ref,half);
                CHECK(graph::reshape(vx,vr));
                runOne(vr.params,x,{},got,half);
                checkClose("reshape",got,x,half);
            }

            // concat
            {
                std::vector<float> a(24),b(16);
                for (size_t i=0;i<24;++i) a[i]=float(i+1);
                for (size_t i=0;i<16;++i) b[i]=float(100+i);
                auto va=makeVal({2,3,4},bits),vb=makeVal({2,2,4},bits),vc=makeVal({2,5,4},bits);
                CHECK(graph::concat(va,vb,1,vc));
                runOne(vc.params,a,b,got,half);
                ref.resize(40);
                for (size_t n=0;n<2;++n) {
                    for (size_t c=0;c<3;++c) for (size_t w=0;w<4;++w) ref[(n*5+c)*4+w]=a[(n*3+c)*4+w];
                    for (size_t c=0;c<2;++c) for (size_t w=0;w<4;++w) ref[(n*5+3+c)*4+w]=b[(n*2+c)*4+w];
                }
                checkClose("concat-axis1",got,ref,half);
            }

            // slice (1D, 3D, 5D)
            {
                std::vector<float> x(24);
                for (size_t i=0;i<24;++i) x[i]=float(i+1);
                auto vx1=makeVal({24},bits),vs1=makeVal({7},bits);
                CHECK(graph::slice(vx1,{5},{7},vs1));
                runOne(vs1.params,x,{},got,half);
                checkClose("slice-1d",got,std::vector<float>(x.begin()+5,x.begin()+12),half);
                auto vx3=makeVal({2,3,4},bits),vs3=makeVal({2,2,2},bits);
                CHECK(graph::slice(vx3,{0,1,2},{2,2,2},vs3));
                runOne(vs3.params,x,{},got,half);
                ref.clear();
                for (size_t n=0;n<2;++n) for (size_t c=1;c<3;++c) for (size_t w=2;w<4;++w)
                    ref.push_back(x[(n*3+c)*4+w]);
                checkClose("slice-3d",got,ref,half);
                auto vx5=makeVal({2,2,1,3,2},bits),vs5=makeVal({1,2,1,2,1},bits);
                CHECK(graph::slice(vx5,{1,0,0,1,1},{1,2,1,2,1},vs5));
                runOne(vs5.params,x,{},got,half);
                ref.clear();
                for (size_t d1=0;d1<2;++d1) for (size_t d3=1;d3<3;++d3)
                    ref.push_back(x[(((1*2+d1)*1+0)*3+d3)*2+1]);
                checkClose("slice-5d",got,ref,half);
            }

            // pad (1D constant, 2D zero, 5D constant)
            {
                std::vector<float> x={1,2,3,4,5,6};
                auto vx1=makeVal({6},bits),vp1=makeVal({10},bits);
                CHECK(graph::pad(vx1,{1},{3},-7.5f,vp1));
                runOne(vp1.params,x,{},got,half);
                checkClose("pad-1d",got,{-7.5f,1,2,3,4,5,6,-7.5f,-7.5f,-7.5f},half);
                auto vx2=makeVal({2,3},bits),vp2=makeVal({4,5},bits);
                CHECK(graph::pad(vx2,{1,1},{1,1},0.f,vp2));
                runOne(vp2.params,x,{},got,half);
                ref={0,0,0,0,0, 0,1,2,3,0, 0,4,5,6,0, 0,0,0,0,0};
                checkClose("pad-2d",got,ref,half);
                auto vx5=makeVal({1,2,1,3,1},bits),vp5=makeVal({1,2,2,3,1},bits);
                CHECK(graph::pad(vx5,{0,0,1,0,0},{0,0,0,0,0},3.5f,vp5));
                runOne(vp5.params,x,{},got,half);
                ref.assign(12,3.5f);
                for (size_t d1=0;d1<2;++d1) for (size_t d3=0;d3<3;++d3)
                    ref[(d1*2+1)*3+d3]=x[d1*3+d3];
                checkClose("pad-5d",got,ref,half);
            }

            // batched 4D matmul with broadcast + transposeX/Y (distinct M=2, K=3, N=4)
            {
                std::vector<float> a(12),b(36);
                for (size_t i=0;i<a.size();++i) a[i]=round(float(int(i)-5)*0.5f);
                for (size_t i=0;i<b.size();++i) b[i]=round(float(int(i%7)-3)*0.5f);
                auto va=makeVal({2,1,3,2},bits),vb=makeVal({1,3,4,3},bits),vo=makeVal({2,3,2,4},bits);
                CHECK(graph::matmul(va,vb,true,true,vo));
                runOne(vo.params,a,b,got,half);
                ref.assign(48,0.f);
                for (size_t b0=0;b0<2;++b0) for (size_t b1=0;b1<3;++b1)
                    for (size_t m=0;m<2;++m) for (size_t n=0;n<4;++n) {
                        float s=0.f;
                        for (size_t k=0;k<3;++k)
                            s+=a[(b0*3+k)*2+m]*b[(b1*4+n)*3+k];
                        ref[((b0*3+b1)*2+m)*4+n]=s;
                    }
                checkClose("matmul-4d-bcast-tt",got,ref,half);
            }

            // conv_2d (stride, asymmetric pad, dilation, groups=2)
            {
                const uint32_t N=1,Ci=4,Hi=4,Wi=4,Co=2,Kh=2,Kw=2;
                std::vector<float> x(N*Ci*Hi*Wi),w(Co*(Ci/2)*Kh*Kw);
                for (size_t i=0;i<x.size();++i) x[i]=round(float(int(i%11)-5)*0.25f);
                for (size_t i=0;i<w.size();++i) w[i]=round(float(int(i%5)-2)*0.5f);
                graph::Window2D cfg{1,2,1,0,0,1,2,1,2,false};
                // effH=(2-1)*2+1=3, Ho=(4+1+0-3)/1+1=3; effW=2, Wo=(4+0+1-2)/2+1=2
                auto vx=makeVal({N,Ci,Hi,Wi},bits),vw=makeVal({Co,Ci/2,Kh,Kw},bits),vo=makeVal({N,Co,3,2},bits);
                CHECK(graph::conv2d(vx,vw,cfg,vo));
                runOne(vo.params,x,w,got,half);
                ref.assign(N*Co*3*2,0.f);
                for (uint32_t oc=0;oc<Co;++oc) for (uint32_t oh=0;oh<3;++oh) for (uint32_t ow=0;ow<2;++ow) {
                    float s=0.f;
                    uint32_t g=oc;
                    for (uint32_t ic=0;ic<2;++ic) for (uint32_t kh=0;kh<2;++kh) for (uint32_t kw=0;kw<2;++kw) {
                        int ih=int(oh*cfg.strideH+kh*cfg.dilationH)-int(cfg.padTop);
                        int iw=int(ow*cfg.strideW+kw*cfg.dilationW)-int(cfg.padLeft);
                        if (ih>=0 && ih<int(Hi) && iw>=0 && iw<int(Wi))
                            s+=x[((g*2+ic)*Hi+ih)*Wi+iw]*w[((oc*2+ic)*Kh+kh)*Kw+kw];
                    }
                    ref[(oc*3+oh)*2+ow]=s;
                }
                checkClose("conv2d-grouped-dilated",got,ref,half);
            }

            // max_pool_2d & avg_pool_2d (exclude & include pad)
            {
                std::vector<float> x(18);
                for (size_t i=0;i<18;++i) x[i]=round(float(int(i)-8)*0.5f);
                auto vx=makeVal({1,2,3,3},bits),vo=makeVal({1,2,3,3},bits);
                graph::Window2D cfg{1,1,1,1,1,1,1,1,1,false};
                CHECK(graph::pool2d(vx,3,3,cfg,false,vo));
                runOne(vo.params,x,{},got,half);
                ref.assign(18,0.f);
                for (int c=0;c<2;++c) for (int oh=0;oh<3;++oh) for (int ow=0;ow<3;++ow) {
                    float m=-INFINITY;
                    for (int kh=0;kh<3;++kh) for (int kw=0;kw<3;++kw) {
                        int ih=oh+kh-1,iw=ow+kw-1;
                        if (ih>=0 && ih<3 && iw>=0 && iw<3) m=std::max(m,x[(c*3+ih)*3+iw]);
                    }
                    ref[(c*3+oh)*3+ow]=m;
                }
                checkClose("max_pool_2d",got,ref,half);
                for (bool inc:{false,true}) {
                    cfg.countIncludePad=inc;
                    CHECK(graph::pool2d(vx,3,3,cfg,true,vo));
                    runOne(vo.params,x,{},got,half);
                    for (int c=0;c<2;++c) for (int oh=0;oh<3;++oh) for (int ow=0;ow<3;++ow) {
                        float s=0.f; int cnt=0;
                        for (int kh=0;kh<3;++kh) for (int kw=0;kw<3;++kw) {
                            int ih=oh+kh-1,iw=ow+kw-1;
                            if (ih>=0 && ih<3 && iw>=0 && iw<3) { s+=x[(c*3+ih)*3+iw]; ++cnt; }
                        }
                        ref[(c*3+oh)*3+ow]=s/float(inc?9:cnt);
                    }
                    checkClose(inc?"avg_pool_2d-inc":"avg_pool_2d-exc",got,ref,half);
                }
            }
            std::printf("PASS Apple GPU %s all 12 new ML operators (softmax, gelu, layer_norm, transpose, reshape, concat, slice, pad, batched matmul, conv_2d, max/avg_pool_2d)\n",
                        half?"F16":"F32");
        }
    }
};
#else
struct Transport final : Channel {
    HostChannel host;
    uint64_t next=UINT64_C(1)<<32;
    struct Import {uint64_t size,va=0;};
    std::map<uint64_t,Import> imported;
    std::vector<std::array<uint64_t,4>> launches;
    std::vector<std::array<uint32_t,16>> params;
    std::vector<std::array<uint32_t,4>> lengths;
    id<MTLHeap> heap=nil;
    NSUInteger activationBytes=0;
    bool singleActivation=false;
    unsigned privateWrites=0,sharedWrites=0;
    Transport(Events &events,bool coherent):host(events) {
        if (coherent) host.params.flags|=NativeAdrenoParamsImportRwCoherent;
        else host.params.flags&=~NativeAdrenoParamsImportRwCoherent;
        host.device.va_size=128u<<20;
        host.params.max_bo_bytes=16u<<20;
        host.allowBatch=true;
    }
    IOReturn map(uint32_t t,void **p,uint64_t *n) override {return host.map(t,p,n);}
    IOReturn unmap(uint32_t t,void *p) override {return host.unmap(t,p);}
    IOReturn close() override {CHECK(imported.empty());return host.close();}

    void inspect(const NativeAdrenoAbiSubmitBuffer &ib)
    {
        using namespace sm8850gpu::compute::detail;
        auto &program=host.program(ib,0xa9b3);
        auto code=static_cast<const uint32_t *>(program.data);
        CHECK(program.permissions==1 && std::any_of(code,code+program.bytes/4,[](auto x){return x!=0;}));
        auto p=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1)),end=p+ib.bytes/4;
        const auto *body=(size_t(end-p)>=sm8850gpu::context::prefixWords &&
            !std::memcmp(p,sm8850gpu::context::prefix.data(),sm8850gpu::context::commonWords*4))
            ? p+sm8850gpu::context::prefixWords : p;
        auto base=std::find(body,end,pkt4(0xa9f8,2));
        auto count=std::find(body,end,pkt4(0xaa00,1));
        auto grid=std::find(body,end,sm8850gpu::pkt7(0x33,4));
        CHECK(end-base>=3 && end-count>=2 && count[1]==4);
        CHECK(end-grid>=5 && !grid[1] && grid[2]==1 && grid[3]==1 && grid[4]==1);
        auto address=base[1]|(uint64_t(base[2])<<32);
        auto d=reinterpret_cast<const uint32_t *>(host.translate(address,4*64,1));
        std::array<uint64_t,4> slots{};
        std::array<uint32_t,4> words{};
        for (unsigned i=0;i<4;++i) {
            slots[i]=d[0]|(uint64_t(d[1]&0x1ffffu)<<32);
            words[i]=d[2];
            CHECK(slots[i] && words[i]);
            d+=16;
        }
        // Descriptors extend from the offset through the end of the BO.
        // No writable range can overlap inputs or the parameter block.
        for (unsigned i:{0u,1u,3u})
            CHECK(slots[i]+4ull*words[i]<=slots[2] || slots[2]+4ull*words[2]<=slots[i]);
        // Parameter blocks occupy separate CPU-backed storage. Resolve
        // them through the transport's live mappings, never a raw GPU VA.
        std::array<uint32_t,16> layer{};
        CHECK(words[3]>=layer.size() && heap && heap.usedSize==activationBytes);
        std::memcpy(layer.data(),host.translate(slots[3],sizeof(layer),3),sizeof(layer));
        if (activationBytes && (singleActivation ? launches.size()==5 : launches.size()<2)) {
            auto size=singleActivation ? activationBytes : activationBytes/2;
            CHECK(launches.empty() || launches.front()[2]!=slots[2]);
            if (heap.storageMode==MTLStorageModePrivate) {
                auto match=std::find_if(host.bos.begin(),host.bos.end(),[&](const auto &b) {
                    return b.second.va==slots[2];
                });
                CHECK(match!=host.bos.end());
                const auto &bo=match->second;
                CHECK(bo.permissions==3 && !bo.mapped && !bo.leased && bo.bytes==size);
                ++privateWrites;
            } else {
                CHECK(std::count_if(imported.begin(),imported.end(),[&](const auto &b) {
                    return b.second.va==slots[2] && b.second.size==size;
                })==1);
                ++sharedWrites;
            }
        }
        CHECK(layer[0] && layer[1] && layer[2]);
        params.push_back(layer);
        lengths.push_back(words);
        launches.push_back(slots);
    }
    IOReturn call(uint32_t m,const void *in,size_t n,void *out,size_t len) override
    {
        auto read=[&](auto &o){CHECK(in && n==sizeof(o));std::memcpy(&o,in,n);};
        auto reply=[&](auto o){CHECK(out && len==sizeof(o));std::memcpy(out,&o,len);};
        if (m==NativeAdrenoMethodBoImport) {
            NativeAdrenoAbiBoImport q{}; read(q);
            CHECK(q.address && !(q.address%4096) && q.bytes && !(q.bytes%4096));
            CHECK(host.params.flags&NativeAdrenoParamsImportRwCoherent);
            imported[++next]={q.bytes};
            reply(NativeAdrenoAbiBoAllocReply{next});
            return kIOReturnSuccess;
        }
        if (m==NativeAdrenoMethodBoMap) {
            NativeAdrenoAbiBoMap q{}; read(q);
            if (imported.count(q.handle)) {
                CHECK(q.permissions==3 && q.reserved==xmetal::driver::abi::MapRequireWritableCoherentImport);
                auto &b=imported.at(q.handle);
                CHECK(!b.va && q.iova>=host.device.va_start && q.iova+b.size<=host.device.va_start+host.device.va_size);
                b.va=q.iova;
                reply(NativeAdrenoAbiBoMapReply{q.iova});
                return kIOReturnSuccess;
            }
        }
        if (m==NativeAdrenoMethodBoFree) {
            NativeAdrenoAbiBoFree q{}; read(q);
            if (imported.erase(q.handle)) return kIOReturnSuccess;
        }
        if (m==NativeAdrenoMethodWaitFence) {
            NativeAdrenoAbiWaitFence q{}; read(q);
            CHECK(host.busy && q.fence==host.events.submissions && host.batch.buffer_count);
            for (unsigned i=0;i<host.batch.buffer_count;++i) inspect(host.batch.buffers[i]);
            ++host.events.waits;
            host.busy=false;
            return kIOReturnSuccess;
        }
        return host.call(m,in,n,out,len);
    }

    void check(const std::vector<Binding> &items)
    {
        auto address=[&](size_t i){return [(id)items[i].tensor backing]->gpuAddress()+items[i].tensor.bufferOffset;};
        const auto bytes=items[0].half ? 2u : 4u;
        for (size_t i=0;i<launches.size();++i) {
            auto &p=params[i];
            // A three-element F16 vector needs the second descriptor word.
            CHECK(lengths[i][0]>=(p[1]*bytes+3)/4 && lengths[i][1]>=(p[2]*bytes+3)/4);
            CHECK(lengths[i][2]>=(p[0]*bytes+3)/4);
        }
        for (size_t i=0;i<launches.size();++i)
            CHECK(launches[i][3]==launches.front()[3]+i*64);
        if (items.size()==2) {
            CHECK(activationBytes && (heap.storageMode==MTLStorageModePrivate ?
                  privateWrites==2 && !sharedWrites : sharedWrites==2 && !privateWrites));
            CHECK(launches.size()==3 && launches[0][0]==address(0));
            CHECK(launches[1][0]==launches[0][2] && launches[2][0]==launches[1][2]);
            CHECK(launches[2][2]==address(1));
            auto &m=params[0];
            CHECK(m[0]==2 && m[1]==4 && m[2]==8 && m[3]==6 && m[4]==1 && m[5]==2 && m[6]==4);
            CHECK(params[1][3]==2 && params[2][3]==5);
        } else if (items.size()==8) {
            CHECK(singleActivation && activationBytes && launches.size()==8);
            CHECK(heap.storageMode==MTLStorageModePrivate ?
                  privateWrites==1 && !sharedWrites : sharedWrites==1 && !privateWrites);
            constexpr unsigned ops[]={21,22,23,24,25,10,26,27},counts[]={8,3,6,24,24,24,24,24};
            constexpr unsigned masks[]={2,5,1},reduced[]={3,8,4},step[]={4,0,1};
            for (unsigned i=0;i<8;++i) {
                auto &p=params[i];
                auto read=i==6 ? launches[5][2] : address(0);
                CHECK(launches[i][0]==read && launches[i][1]==read);
                if (i!=5) CHECK(launches[i][2]==address(i<5 ? i+1 : i));
                CHECK(p[3]==ops[i] && p[0]==counts[i] && p[1]==24 && p[2]==24);
                if (i<3) CHECK(p[4]==3 && p[5]==step[i] && p[6]==reduced[i] && p[7]==masks[i] &&
                               p[8]==4 && p[9]==3 && p[10]==2);
            }
        } else if (items.size()==7) {
            CHECK(launches.size()==6 && !activationBytes && !privateWrites && !sharedWrites);
            constexpr unsigned ops[]={17,18,19,20,19,20}, counts[]={24,24,8,6,3,3};
            constexpr unsigned masks[]={0,0,2,1,5,5}, reduced[]={0,0,3,4,8,8};
            for (unsigned i=0;i<6;++i) {
                auto &p=params[i];
                CHECK(launches[i][0]==address(0) && launches[i][1]==address(0) && launches[i][2]==address(1+i));
                CHECK(p[3]==ops[i] && p[0]==counts[i] && p[1]==24 && p[2]==24);
                CHECK(p[4]==(i<2 ? 0u : 3u) && p[5]==(i==2 ? 4u : i==3 ? 1u : 0u) && p[6]==reduced[i]);
                if (i>=2) CHECK(p[7]==masks[i] && p[8]==4 && p[9]==3 && p[10]==2);
            }
        } else if (items.size()==15) {
            CHECK(launches.size()==13 && !activationBytes && !privateWrites && !sharedWrites);
            constexpr unsigned ops[]={2,3,4,7,8,9,10,11,12,13,14,15,16};
            for (unsigned i=0;i<13;++i) {
                const auto &p=params[i];
                const bool binary=i<6, root=i==8;
                CHECK(p[3]==ops[i] && launches[i][2]==address(i+2));
                CHECK(launches[i][0]==address(root) && launches[i][1]==address(binary || root));
                CHECK(p[0]==(binary ? 24u : root ? 4u : 6u) && p[1]==(root ? 4u : 6u) &&
                      p[2]==(binary || root ? 4u : 6u));
                if (binary) {
                    CHECK(p[4]==3 && p[7]==0x205 && p[8]==3 && p[9]==4 && p[10]==2);
                    for (unsigned j=11;j<16;++j) CHECK(!p[j]);
                } else CHECK(!p[4]);
            }
        } else {
            CHECK(items.size()==4 && launches.size()==2 && !activationBytes && !privateWrites && !sharedWrites);
            for (size_t i=0;i<2;++i) {
                CHECK(launches[i][0]==address(0) && launches[i][1]==address(1) && launches[i][2]==address(2+i));
                CHECK(params[i][0]==6 && params[i][1]==6 && params[i][2]==3 && params[i][3]==2+i);
            }
        }
        privateWrites=sharedWrites=0;
        launches.clear();
        lengths.clear();
        params.clear();
    }
};
#endif

using State=id<MTL4MachineLearningPipelineState>;
struct Test {
    id<MTLDevice> device;
    id<MTL4Compiler> compiler;
    id<MTL4CommandQueue> queue;
#if !XMETAL_APPLE_REFERENCE
    Transport *transport;
    unsigned launches=0,recordingErrors=0,dispatchErrors=0;
    Test(Events &events,bool coherent=true) {
        auto ch=std::make_unique<Transport>(events,coherent);
        transport=ch.get();
        std::shared_ptr<Session> s;
        CHECK(!Session::open(std::move(ch),s));
        device=(id)[[xMetalDevice alloc] initWithSession:std::move(s)];
#else
    Kernels kernels;
    Test(NSURL *library) {
        device=MTLCreateSystemDefaultDevice();
        std::printf("Apple Metal device %s\n",device.name.UTF8String);
        kernels.load(device,library);
#endif
        NSError *error=nil;
        compiler=[device newCompilerWithDescriptor:[MTL4CompilerDescriptor new] error:&error];
        queue=[device newMTL4CommandQueue];
        CHECK(device && compiler && !error && queue);
    }

    State compile(MTL4MachineLearningPipelineDescriptor *desc,bool async,bool ok=true)
    {
        __block State state=nil;
        __block NSError *error=nil;
        if (async) {
            auto ready=dispatch_semaphore_create(0);
            auto task=[compiler newMachineLearningPipelineStateWithDescriptor:desc
                completionHandler:^(State p,NSError *e) {
                    state=p;error=e;
                    dispatch_semaphore_signal(ready);
                }];
            CHECK(task && !dispatch_semaphore_wait(ready,dispatch_time(DISPATCH_TIME_NOW,30*NSEC_PER_SEC)));
            [task waitUntilCompleted];
            CHECK(task.compiler && task.status==MTL4CompilerTaskStatusFinished);
#if XMETAL_APPLE_REFERENCE
            // Metal API Validation wraps the compiler but task.compiler
            // refers to the original compiler on the same GPU.
            CHECK(task.compiler.device.registryID==compiler.device.registryID);
#else
            CHECK(task.compiler==compiler);
#endif
        } else state=[compiler newMachineLearningPipelineStateWithDescriptor:desc error:&error];
        if (ok && error) NSLog(@"ML compiler failure %@",error);
        CHECK(bool(state)==ok && !error==ok);
        return state;
    }

    enum Mode { Valid,MissingInput,MissingOutput,NonresidentInput,NonresidentOutput,NonresidentHeap,
                BadShape,BadFormat,BadUsage,AliasedOutput,NotTensor,OccupiedSlot };
    void dispatch(State ps,const std::vector<Binding> &items,id<MTLHeap> heap,Mode mode)
    {
        NSError *error=nil;
        auto desc=[MTL4ArgumentTableDescriptor new];
        desc.maxBufferBindCount=items.size();
        desc.initializeBindings=YES;
        auto table=[device newArgumentTableWithDescriptor:desc error:&error];
        CHECK(table && !error);
        auto set=[device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
        CHECK(set && !error);
        for (size_t i=0;i<items.size();++i) {
            id<MTLTensor> tensor=items[i].tensor;
            if (mode==AliasedOutput && i==items.size()-1) tensor=items[0].tensor;
            if (!i && (mode==BadShape || mode==BadFormat || mode==BadUsage)) {
                auto td=[MTLTensorDescriptor new];
                td.usage=mode==BadUsage ? MTLTensorUsageCompute : MTLTensorUsageMachineLearning;
                td.resourceOptions=MTLResourceStorageModeShared;
                td.dimensions=mode==BadShape ? extents({NSInteger(items[0].count)}) : tensor.dimensions;
                td.dataType=mode==BadFormat ? (items[0].half ? MTLTensorDataTypeFloat32 : MTLTensorDataTypeFloat16) :
                                              tensor.dataType;
                tensor=[device newTensorWithDescriptor:td error:&error];
                CHECK(tensor && !error);
            }
            if (!(mode==NonresidentInput && !i) && !(mode==NonresidentOutput && i==items.size()-1))
                [set addAllocation:tensor];
            if (!(mode==MissingInput && !i) && !(mode==MissingOutput && i==items.size()-1))
                [table setResource:tensor.gpuResourceID atBufferIndex:i];
        }
        if (mode==NotTensor) {
            auto b=[device newBufferWithLength:256 options:0];
            [set addAllocation:b];
            [table setAddress:b.gpuAddress atIndex:0];
        }
        [set addAllocation:ps];
        if (mode!=NonresidentHeap) [set addAllocation:heap];
        [set commit];
        auto allocator=[device newCommandAllocator];
        auto cmd=[device newCommandBuffer];
        [cmd beginCommandBufferWithAllocator:allocator];
        [cmd useResidencySet:set];
        auto e=[cmd machineLearningCommandEncoder];
        CHECK(e);
#if !XMETAL_APPLE_REFERENCE
        auto invalid=[&](id<MTLHeap> h) {
            @try { [e dispatchNetworkWithIntermediatesHeap:h]; CHECK(false); }
            @catch (NSException *ex) { CHECK([ex.name isEqual:NSInvalidArgumentException]); ++recordingErrors; }
        };
        if (mode==Valid) invalid(heap);
#endif
        [e setPipelineState:ps];
#if !XMETAL_APPLE_REFERENCE
        if (mode==Valid) invalid(heap);
#endif
        [e setArgumentTable:table];
#if !XMETAL_APPLE_REFERENCE
        if (mode==Valid) {
            auto hd=[MTLHeapDescriptor new];
            hd.size=64;
            hd.type=MTLHeapTypePlacement;
            hd.storageMode=heap.storageMode;
            if (items.size()==2) {
                auto small=[device newHeapWithDescriptor:hd];
                CHECK(small && small.size<ps.intermediatesHeapSize);
                invalid(small);
            }
            hd.size=ps.intermediatesHeapSize;
            hd.type=MTLHeapTypeAutomatic;
            auto automatic=[device newHeapWithDescriptor:hd];
            CHECK(automatic);
            invalid(automatic);
        }
#endif
        [e dispatchNetworkWithIntermediatesHeap:heap];
#if !XMETAL_APPLE_REFERENCE
        // Dispatch consumes the current table. A later edit cannot repair an
        // invalid binding or invalidate an already recorded dispatch.
        [table setResource:mode==Valid ? MTLResourceID{} : items[0].tensor.gpuResourceID atBufferIndex:0];
#endif
        [e endEncoding];
        [cmd endCommandBuffer];
        auto options=[MTL4CommitOptions new];
        auto done=dispatch_semaphore_create(0);
        __block NSError *result=nil;
        [options addFeedbackHandler:^(id<MTL4CommitFeedback> feedback) {
            result=feedback.error;
            dispatch_semaphore_signal(done);
        }];
#if !XMETAL_APPLE_REFERENCE
        // Occupy the second slot with an exact alias of the requested
        // length. The first slot must be returned if allocation then fails.
        id<MTLBuffer> conflict=nil;
        if (mode==OccupiedSlot) {
            CHECK(items.size()==2 && ps.intermediatesHeapSize);
            conflict=[heap newBufferWithLength:items.back().count*(items.back().half ? 2 : 4)
                                      options:heap.resourceOptions offset:ps.intermediatesHeapSize/2];
            CHECK(conflict && conflict.heapOffset==ps.intermediatesHeapSize/2 &&
                  conflict.allocatedSize==ps.intermediatesHeapSize/2);
        }
        transport->heap=heap;
        transport->singleActivation=items.size()==8;
        if (items.size()>2 && !transport->singleActivation) CHECK(ps.intermediatesHeapSize==64);
        transport->activationBytes=(items.size()==2 || transport->singleActivation) ? ps.intermediatesHeapSize : 0;
        auto before=transport->host.events.submissions;
#endif
        __unsafe_unretained id<MTL4CommandBuffer> commands[]={cmd};
        [queue commit:commands count:1 options:options];
        CHECK(!dispatch_semaphore_wait(done,dispatch_time(DISPATCH_TIME_NOW,30*NSEC_PER_SEC)));
        if (bool(result)==(mode==Valid)) NSLog(@"Unexpected ML feedback %d %@",mode,result);
        CHECK(!result==(mode==Valid));
#if !XMETAL_APPLE_REFERENCE
        if (mode==Valid) {
            launches+=transport->launches.size();
            transport->check(items);
        } else {
            CHECK(transport->launches.empty() && transport->host.events.submissions==before);
            ++dispatchErrors;
        }
        transport->heap=nil;
        if (conflict) CHECK(heap.usedSize==conflict.allocatedSize);
#endif
        [allocator reset];
    }

    void model(NSURL *url)
    {
#if !XMETAL_APPLE_REFERENCE
        launches=recordingErrors=dispatchErrors=0;
        const bool coherent=transport->host.params.flags&NativeAdrenoParamsImportRwCoherent;
#endif
        const auto graph=parse(url);
        const auto &r=graph.signature;
        NSError *error=nil;
        auto lib=[device newLibraryWithURL:url error:&error];
        if (!lib) NSLog(@"ML library failure %@",error);
        CHECK(lib && !error && [lib.functionNames isEqual:@[@"main"]]);
        auto f=[MTL4LibraryFunctionDescriptor new];
        f.library=lib;
        f.name=@"main";
        auto p=[MTL4MachineLearningPipelineDescriptor new];
        p.machineLearningFunctionDescriptor=f;
        p.label=url.lastPathComponent;
        p.options=[MTL4PipelineOptions new];
        p.options.shaderReflection=MTL4ShaderReflectionBindingInfo;
        std::vector<Binding> items;
        for (const auto &t:r.inputs) items.emplace_back(device,t,true);
        for (const auto &t:r.outputs) items.emplace_back(device,t,false);
        for (bool async:{false,true}) @autoreleasepool {
            for (NSUInteger i=0;i<items.size();++i) {
                if (items[i].input) items[i].upload(async);
                if (async && items[i].input) [p setInputDimensions:items[i].tensor.dimensions atBufferIndex:i];
            }
            auto ps=compile(p,async);
            CHECK(ps.device==device && [ps.label isEqual:p.label] && ps.reflection.bindings.count==items.size());
            CHECK(ps.intermediatesHeapSize);
            for (NSUInteger i=0;i<items.size();++i) items[i].verify((id)ps.reflection.bindings[i],i);
            for (auto storage:{MTLStorageModeShared,MTLStorageModePrivate}) @autoreleasepool {
                auto hd=[MTLHeapDescriptor new];
                hd.type=MTLHeapTypePlacement;
                hd.storageMode=storage;
                hd.size=ps.intermediatesHeapSize;
                auto heap=[device newHeapWithDescriptor:hd];
#if !XMETAL_APPLE_REFERENCE
                if (!coherent && storage==MTLStorageModeShared) {
                    CHECK(!heap);
                    continue;
                }
#endif
                CHECK(heap && heap.size>=ps.intermediatesHeapSize && heap.storageMode==storage);
                for (auto &item:items) if (!item.input) item.upload(async);
#if !XMETAL_APPLE_REFERENCE
                if (!async && items.size()==2) @autoreleasepool {dispatch(ps,items,heap,OccupiedSlot);}
#endif
                dispatch(ps,items,heap,Valid);
#if XMETAL_APPLE_REFERENCE
                for (const auto &item:items) if (!item.input) item.verifyOutput(async);
                kernels.compare(graph,items);
#else
                if (async) continue;
                for (auto mode:{MissingInput,MissingOutput,NonresidentInput,NonresidentOutput,NonresidentHeap,
                                BadShape,BadFormat,BadUsage,NotTensor})
                    @autoreleasepool {dispatch(ps,items,heap,mode);}
                if (items.size()==4) dispatch(ps,items,heap,AliasedOutput);
#endif
            }
        }
#if !XMETAL_APPLE_REFERENCE
        [p setInputDimensions:extents({1}) atBufferIndex:0];
        compile(p,false,false);
        f.name=@"missing";
        [p setInputDimensions:nil atBufferIndex:0];
        p.machineLearningFunctionDescriptor=f;
        compile(p,true,false);
        std::printf("PASS %s %s, %u A840 launches, %u recording, %u dispatch and 2 compiler rejections\n",
                    p.label.UTF8String,coherent ? "shared and private placement" : "private without coherent imports",
                    launches,recordingErrors,dispatchErrors);
#else
        std::printf("PASS %s shared and private placement, sync and async pipelines, %zu reflected tensors, graph and reflection negatives\n",
                    p.label.UTF8String,items.size());
#endif
    }
};
}

int main(int argc,char **argv)
{
    checkBroadcast();
    checkReduction();
    checkNewOps();
#if XMETAL_APPLE_REFERENCE
    CHECK(argc==4 && !std::strcmp(argv[1],"--apple"));
#else
    CHECK(argc==2);
    Events events;
#endif
    @autoreleasepool {
#if XMETAL_APPLE_REFERENCE
        Test t([NSURL fileURLWithPath:@(argv[3])]);
        t.kernels.verifyNewOps();
#else
        Test t(events);
#endif
        auto root=[NSURL fileURLWithPath:@(argv[argc==4 ? 2 : 1]) isDirectory:YES];
        for (NSString *name in @[@"Tiny.mtlpackage",@"fp16.mtlpackage",@"fp32.mtlpackage",
                                @"grid16.mtlpackage",@"grid32.mtlpackage",
                                @"math16.mtlpackage",@"math32.mtlpackage",
                                @"activation16.mtlpackage",@"activation32.mtlpackage"])
            @autoreleasepool {t.model([root URLByAppendingPathComponent:name isDirectory:YES]);}
    }
#if !XMETAL_APPLE_REFERENCE
    CHECK(events.waitForClose() && events.submissions==events.waits && !events.abandoned);
    // Shared placement is unavailable without coherent imports. Private
    // activations must still compile and run using owned parameter storage.
    Events owned;
    @autoreleasepool {
        Test t(owned,false);
        auto root=[NSURL fileURLWithPath:@(argv[1]) isDirectory:YES];
        t.model([root URLByAppendingPathComponent:@"Tiny.mtlpackage" isDirectory:YES]);
    }
    CHECK(owned.waitForClose() && owned.submissions==owned.waits && !owned.abandoned);
#endif
}
