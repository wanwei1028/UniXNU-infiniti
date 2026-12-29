// SPDX-License-Identifier: BSD-2-Clause-Patent
// Host-only synthetic completed responses, never a channel or a transmit operation.
#include "InfinitiPerfResponses.h"
#include <cassert>
#include <cstdio>
#include <initializer_list>

using namespace infiniti_perf;
static constexpr auto ok = Error::Ok;

static Reply record(Kind kind, std::initializer_list<uint32_t> data, uint32_t skip=0, uint32_t domain=1)
{
    Reply r{};
    r.context = {6,domain,skip,777,kind,12000};
    assert(data.size() <= 24);
    for(auto x : data) r.values[r.count++]=x;
    return r;
}
static void checkWire()
{
    uint8_t bytes[128]{};
    // Completed reply for a level observation, protocol 0x13, token 777.
    auto put=[&](size_t at,uint32_t x){assert(at<=124);for(unsigned i=0;i<4;++i)bytes[at+i]=uint8_t(x>>(8*i));};
    Metadata expect{6,1,0,777,Kind::Level,12000};
    const uint32_t header=(777u<<18) | (0x13u<<10) | 8;
    put(4,1);put(20,12);put(24,header);put(32,119);
    Reply r{};
    auto read=[&](){return decode(bytes,sizeof(bytes),expect,r);};
    assert(read()==ok&&r.count==1&&r.values[0]==119);
    for(unsigned i=0;i<128;++i)assert(decode(bytes,i,expect,r)==Error::InvalidInput&&r.count==0);
    assert(decode(nullptr,128,expect,r)==Error::InvalidInput);
    expect.session=0;assert(read()==Error::Unmatched);expect.session=6;
    expect.token=778;assert(read()==Error::Unmatched);expect.token=777;
    for(unsigned bit=0;bit<32;++bit){
        put(24,header^(1U<<bit));assert(read()!=ok&&r.count==0);
    }
    put(24,header);
    for(unsigned n=0;n<=255;++n){
        put(20,n);bool proper=n>=8&&n<=104&&!(n&3);
        assert((read()==ok)==proper);
        if(proper)assert(r.count==(n-8)/4);else assert(!r.count);
    }
    put(20,UINT32_MAX);assert(read()==Error::BadLength);
    put(20,12);put(4,0);assert(read()==Error::Incomplete);
    put(4,3);assert(read()==Error::LinkError);put(4,5);assert(read()==Error::BadHeader);
    put(4,1);put(16,3);assert(read()==Error::BadHeader);put(16,1);
    put(28,0xfffffffeu);assert(read()==Error::RemoteFailure&&r.status==-2&&!r.count);
    put(28,0);assert(read()==ok);
}

int main()
{
    checkWire();
    auto ver=record(Kind::Version,{0x40000});
    auto proto=record(Kind::Attributes,{2,0,0,0});
    auto dom=record(Kind::Domain,{(1u<<25)|(1u<<27),100,2000,2,0,0,0,0});
    Table t{};Observation q{};Bounds b{};
    assert(t.begin(ver,proto,dom)==ok && t.indexed() && t.supportsFast() && !t.ready());
    auto attr=record(Kind::MessageAttributes,{1});
    auto desc=record(Kind::FastMetadata,{0,1,0x3000,0,4,0,0,0,0,0,0});
    attr.context.subject=desc.context.subject=uint8_t(Kind::Level);
    assert(t.auditFastMetadata(attr,desc,Kind::Level)==ok);
    assert(t.auditFastMetadata(attr,desc,Kind::Limits)==Error::Unmatched);
    assert(t.auditFastMetadata(attr,desc,Kind::Domain)==Error::Unsupported);
    desc.values[0]=1;assert(t.auditFastMetadata(attr,desc,Kind::Level)==Error::BadField);desc.values[0]=0;
    desc.values[2]=0x3001;assert(t.auditFastMetadata(attr,desc,Kind::Level)==Error::BadField);desc.values[2]=0x3000;
    attr.values[0]=0;assert(t.auditFastMetadata(attr,desc,Kind::Level)==Error::NoFastChannel);attr.values[0]=1;
    attr.context.subject=desc.context.subject=uint8_t(Kind::Limits);
    assert(t.auditFastMetadata(attr,desc,Kind::Limits)==Error::BadField);
    desc.values[4]=8;assert(t.auditFastMetadata(attr,desc,Kind::Limits)==ok);
    desc.context.domain=0;assert(t.auditFastMetadata(attr,desc,Kind::Limits)==Error::Unmatched);
    desc.context.domain=1;
    auto p1=record(Kind::Levels,{(2u<<16)|2u,10,0,10,1300,119, 20,30,13,2500,11});
    auto p2=record(Kind::Levels,{2,30,80,12,0,0, 40,90,9,5800,78},2);
    auto level=record(Kind::Level,{11});
    auto limits=record(Kind::Limits,{78,119});
    assert(t.append(p1)==ok&&t.count()==2&&!t.ready()&&!t.row(0));
    assert(t.level(level,q)==Error::Incomplete&&!q.hertz);
    assert(t.append(p1)==Error::BadPage);
    auto bad=p2;
    bad.context.session++;assert(t.append(bad)==Error::Unmatched);
    bad=p2;bad.context.domain=0;assert(t.append(bad)==Error::Unmatched);
    bad=p2;bad.context.skip=119;assert(t.append(bad)==Error::BadPage);
    bad=p2;bad.values[0]|=0x1000;assert(t.append(bad)==Error::BadPage);
    bad=p2;bad.values[0]|=0x10000;assert(t.append(bad)==Error::BadPage);
    bad=p2;bad.values[0]|=0x400000;assert(t.append(bad)==Error::TooMany);
    bad=p2;--bad.count;assert(t.append(bad)==Error::BadLength);
    bad=p2;bad.values[1]=20;assert(t.append(bad)==Error::NotOrdered);
    bad=p2;bad.values[6]=10;assert(t.append(bad)==Error::NotOrdered);
    bad=p2;bad.values[8]|=0x10000;assert(t.append(bad)==Error::BadField);
    bad=p2;bad.values[10]=11;assert(t.append(bad)==Error::Duplicate);
    bad=p2;bad.values[10]=0;assert(t.append(bad)==Error::Duplicate);
    assert(t.count()==2&&!t.ready()&&t.append(p2)==ok&&t.ready()&&t.count()==4);
    assert(t.row(1)&&t.row(1)->index==11&&!t.row(4));
    assert(t.level(level,q)==ok && q.hertz==2500000 && q.source==Frequency::Indicative);
    assert(t.level(record(Kind::Level,{0}),q)==ok&&q.source==Frequency::Unreported&&!q.hertz);
    assert(t.level(record(Kind::Level,{30}),q)==Error::UnknownLevel&&!q.hertz);
    assert(t.level(record(Kind::Level,{1}),q)==Error::UnknownLevel);
    assert(t.bounds(limits,b)==ok&&b.maximum.performance==40&&b.minimum.performance==10);
    assert(t.bounds(record(Kind::Limits,{119,78}),b)==Error::InconsistentLimits&&!b.maximum.hertz);
    assert(t.bounds(record(Kind::Limits,{1,78}),b)==Error::UnknownLevel);
    assert(t.level(limits,q)==Error::Unmatched);
    dom.context.domain=2;assert(t.begin(ver,proto,dom)==Error::MissingDomain&&!t.ready());
    dom.context.domain=1;ver.values[0]=0x30000;
    assert(t.begin(ver,proto,dom)==Error::BadField);
    dom.values[0]=0;
    assert(t.begin(ver,proto,dom)==ok&&!t.indexed()&&!t.supportsFast());
    assert(t.auditFastMetadata(attr,desc,Kind::Limits)==Error::NoFastChannel);
    auto p3=record(Kind::Levels,{2,1,60,123,2,80,145});
    assert(t.append(p3)==ok&&t.level(record(Kind::Level,{1}),q)==ok);
    assert(q.source==Frequency::SustainedRatio&&q.hertz==1000000);
    dom.values[3]=0;
    assert(t.begin(ver,proto,dom)==ok&&t.append(p3)==ok&&t.level(record(Kind::Level,{1}),q)==ok);
    assert(!q.hertz&&q.source==Frequency::Unreported);
    ver.values[0]=0x50000;assert(t.begin(ver,proto,dom)==Error::Unsupported&&!t.ready());
    ver.values[0]=0x40000;
    p1.values[0]=2;p1.values[10]=119;
    assert(t.begin(ver,proto,dom)==ok&&t.append(p1)==ok);
    assert(t.level(record(Kind::Level,{20}),q)==ok&&q.hertz==2500000);
    assert(t.level(record(Kind::Level,{119}),q)==Error::UnknownLevel);
    std::puts("PASS v3/v4, sparse or non-indexed levels, independent limits, fast descriptor metadata, partial reports, reply boundaries, status and invalid pages");
}
