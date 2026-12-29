// SPDX-License-Identifier: BSD-2-Clause-Patent
// Synthetic in-memory firmware replies. No system transport.
#include "InfinitiPerfQuery.h"
#include <cassert>
#include <cstdio>
#include <cstring>
#include <initializer_list>

using namespace infiniti_perf;
constexpr Error ok = Error::Ok;

static Board board(const char *hex)
{
    Board b{{},{0,0,0,0,0,0,1,1},256,0,128,{7,8}};
    if (!hex) {
        std::memcpy(b.fdtSha256, auditedFdt, sizeof(b.fdtSha256));
        return b;
    }
    assert(std::strlen(hex)==64);
    for(unsigned i=0;i<32;++i){
        unsigned n;
        assert(std::sscanf(hex+2*i,"%02x",&n)==1&&n<=255);
        b.fdtSha256[i]=uint8_t(n);
    }
    return b;
}

struct Slot {
    uint8_t data[128]{};
    unsigned count=0;
    explicit Slot(const Query &q) { put(4,1);put(20,8);put(24,q.header); }
    void put(size_t offset,uint32_t x) {
        assert(offset<=124);
        for(unsigned i=0;i<4;i++)data[offset+i]=uint8_t(x>>(8*i));
    }
    void add(uint32_t x) { assert(count<24);put(32+4*count++,x);put(20,8+4*count); }
    void add(std::initializer_list<uint32_t> list){for(auto x:list)add(x);}
    Capture capture(const Query &q,uint64_t timestamp)const{return {q.session,q.serial,timestamp,data,128,256};}
};

static void blocked(Reader &r,Error issueError)
{
    Query q{};
    assert(!r.active()&&!r.complete()&&!r.result(0)&&!r.result(1));
    assert(r.failure()==issueError&&r.issue(27,28,q)==Error::InvalidInput&&!q.header&&!q.length);
}

static void reject(const Board &b)
{
    for(unsigned i=0;i<32;++i){
        Board bad=b; bad.fdtSha256[i]^=1;
        Reader r; assert(r.begin(bad,4,1)==Error::Unsupported);blocked(r,Error::Unsupported);
    }
    for(unsigned i=0;i<8;++i){
        Board bad=b;bad.cpuDomain[i]^=1;
        Reader r;assert(r.begin(bad,1,7)==Error::Unsupported);
    }
    for(unsigned i=0;i<5;i++){
        Board bad=b;
        switch(i){case 0:bad.txOffset=0;break;case 1:bad.rxOffset=0x100;break;case 2:bad.slotBytes=256;break;
            case 3:bad.rxMasks[0]=8;break;case 4:bad.rxMasks[1]=7;break;}
        Reader r;assert(r.begin(bad,4,1)==Error::Unsupported);
    }
    for(unsigned i=0;i<12;i++){
        Reader r;
        assert(r.begin(b,1,1023)==ok);
        Query q{},other{};
        assert(r.issue(1,5,q)==ok&&r.active()&&q.serial==1);
        assert(r.issue(2,6,other)==Error::InvalidInput&&r.active()&&!other.length);
        Slot reply(q);reply.add(0x40000);Capture c=reply.capture(q,2);
        Error wanted=Error::Unmatched;
        switch(i){
        case 0:++c.session;break;
        case 1:++c.serial;break;
        case 2:c.observedAt=5;wanted=Error::Incomplete;break;
        case 3:c.observedAt=0;wanted=Error::Incomplete;break;
        case 4:reply.put(28,0xfffffff7);wanted=Error::RemoteFailure;break;
        case 5:reply.put(4,2);wanted=Error::LinkError;break;
        case 6:reply.put(4,0);wanted=Error::Incomplete;break;
        case 7:reply.put(32,0x60000);wanted=Error::Unsupported;break;
        case 8:reply.put(24,q.header^(1u<<18));break;
        case 9:reply.put(20,0xffffffff);wanted=Error::BadLength;break;
        case 10:reply.put(24,q.header|(1<<8));wanted=Error::BadHeader;break;
        case 11:assert(r.expire(4)==Error::InvalidInput&&r.active());assert(r.expire(5)==Error::Incomplete);
                blocked(r,Error::Incomplete);assert(r.consume(c)==Error::InvalidInput);continue;
        }
        assert(r.consume(c)==wanted);
        if(i==4)assert(r.remoteStatus()==-9);
        blocked(r,wanted);
    }
}

static void exercise(const Board &b,unsigned count,unsigned page,bool indexed,bool version4)
{
    Reader r;assert(r.begin(b,0x197,1021)==ok);
    bool tokens[1024]={};unsigned seen[2]={},step=0,reads[2]={};
    while(!r.complete()) {
        assert(!r.result(0)&&!r.result(1)&&step<72);
        Query q{};
        uint64_t stamp=1000+step*10;
        assert(r.issue(stamp,stamp+7,q)==ok&&q.session==0x197&&q.serial==++step&&r.active());
        auto msg=q.header&255u;
        auto token=q.header>>18;
        assert((q.header&0x3ff00)==(0x13u<<10) && !(q.header>>28));
        assert(!tokens[token]&&token==((1021+step-1)&1023u));tokens[token]=true;
        unsigned d=q.args[0];assert(d<2);
        assert(q.length==(msg<=1?4:msg==4?12:8));
        if(msg!=4)assert(!q.args[1]);
        if(msg<=1)assert(!q.args[0]);
        Slot reply(q);
        const auto key=[&](uint32_t pos){return indexed?(100-pos*3):10+pos;};
        switch(msg) {
        case 0:reply.add(version4?0x40000:0x30000);break;
        case 1:reply.add({2,0,0,0});break;
        case 3:reply.add({indexed?1u<<25:0u,0,2400,10,0,0,0,0});break;
        case 4:{
           assert(q.args[1]==seen[d]);
           unsigned n=count-seen[d];if(n>page)n=page;
           assert(n);
           reply.add(n|((count-seen[d]-n)<<16));
           for(unsigned i=0;i<n;++i){
             const auto row=seen[d]++;
             reply.add({10+row,0,2});
             if(version4)reply.add({1000+row+d*100,key(row)});
           }
           break;
        }
        case 6:assert(seen[0]==count&&seen[1]==count);++reads[d];reply.add({key(count-1),key(0)});break;
        case 8:assert(reads[d]==1);++reads[d];reply.add(key(d?0:count-1));break;
        default:assert(false && "non-query message");
        }
        assert(r.consume(reply.capture(q,stamp+2))==ok&&!r.active());
        assert(r.consume(reply.capture(q,stamp+3))==Error::InvalidInput);
    }
    assert(step==8+2*((count+page-1)/page));
    for(unsigned d=0;d<2;++d){
        const auto *sample=r.result(d);
        assert(sample&&reads[d]==2&&sample->table.count()==count&&sample->table.indexed()==indexed);
        assert(sample->inLastBounds() && sample->current.observedAt>sample->limits.maximum.observedAt);
        assert(sample->current.performance==(d?10:10+count-1));
        assert(sample->limits.minimum.performance==10&&sample->limits.maximum.performance==10+count-1);
        assert(sample->current.source==(version4?Frequency::Indicative:Frequency::SustainedRatio));
    }
    Query done{};assert(!r.result(2)&&r.issue(2000,2007,done)==Error::InvalidInput&&!done.length);
}

int main(int argc,char **argv){
    assert(argc <= 2);
    auto b=board(argc == 2 ? argv[1] : nullptr);assert(matches(b));
    reject(b);
    unsigned cases=0;
    for(unsigned n=1;n<=32;n++) {
        for(unsigned page=1;page<=7;page++){exercise(b,n,page,false,false);++cases;}
        for(unsigned page=1;page<=4;page++)for(bool indexed:{false,true}){exercise(b,n,page,indexed,true);++cases;}
    }
    std::printf("PASS %u two-domain memory traces, max 72 matched replies, 45 binding and 12 transaction rejection cases, no transport\n",cases);
}
