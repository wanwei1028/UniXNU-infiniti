// SPDX-License-Identifier: BSD-2-Clause-Patent
// The two opt-in QuartzCore modes use only host fixtures in this test.
#import <Foundation/Foundation.h>
#include "StageDiagnostics.hpp"
#include <fstream>
#include <iterator>
#include <iostream>
#include <filesystem>
using namespace xmetal::profiles;
namespace air=xmetal::air;
namespace fs=std::filesystem;
#define VERIFY(x) do { if(!(x)){std::cerr<<"FAIL line "<<__LINE__<<"\n";return 1;} } while(0)
int main(int argc, char **argv)
{
    if (argc!=3) return 2;
    VERIFY(!quartzProcess() && quartzProcess("/usr/libexec/backboardd"));
    VERIFY(!quartzProcess(nullptr) && !quartzProcess("backboardd") &&
           !quartzProcess("/tmp/backboardd") && !quartzProcess("/usr/libexec/backboardd-helper"));
    bool called=false;
    captureQuartz([&]{called=true;return Words{};});
    capture([&]{called=true;return Words{};});
    VERIFY(!called);
    std::ifstream f(argv[1],std::ios::binary);
    std::vector<uint8_t> bytes(std::istreambuf_iterator<char>{f},{});
    std::string why;
    auto lib=air::Library::open(bytes.data(),bytes.size(),why);
    VERIFY(lib);
    fs::path root(argv[2]);
    VERIFY(fs::is_empty(root) && !fs::is_symlink(root));
#if defined(XMETAL_TRACE_QUARTZCORE_PRESETS)
    std::ofstream output(root/"fixture.xfc",std::ios::binary);
    std::ofstream log(root/"fixture.log");
#else
    int base=open(root.c_str(),O_RDONLY|O_NOFOLLOW|O_DIRECTORY|O_CLOEXEC);
    VERIFY(base>=0 && openQuartzCapture(-1)<0);
    const char *leaf="org.unixnu.xmetal-qc-profiles";
    VERIFY(!symlinkat(".",base,leaf) && openQuartzCapture(base)<0);
    VERIFY(!unlinkat(base,leaf,0) && !mkdirat(base,leaf,0700));
    VERIFY(!chmod((root/leaf).c_str(),0755) && openQuartzCapture(base)<0);
    VERIFY(!chmod((root/leaf).c_str(),0700) && !chmod(root.c_str(),0777) && openQuartzCapture(base)<0);
    VERIFY(!chmod(root.c_str(),0700));
    int fd=openQuartzCapture(base);
    struct stat st{};
    VERIFY(fd>=0 && !fstat(fd,&st) && S_ISREG(st.st_mode) && (st.st_mode&0777)==0600);
#endif
    int total=0;
    for(int target:{1,2,3})
    for(bool perspective:{false,true})
    for(const char *name:{"fixed_frag_lph_cph","fixed_frag_lph_cpf"}) {
        air::FunctionInfo info;
        VERIFY(lib->reflect(name,info,why));
        air::ConstantAssignments ca;
        for (const auto &c:info.constants) {
#if defined(XMETAL_TRACE_QUARTZCORE_PRESETS)
            if (target==2 && c.index==22) continue; // Omitted optional flag, distinct from false.
#endif
            uint32_t value=0;
            switch(c.index){
                case 4:value=target>=2;break;
                case 5:case 7:case 15:case 32:case 51:case 53:value=1;break;
                case 28:value=0x44;break;
                case 29:value=target==3?43:63;break;
                case 35:case 37:case 39:value=target==3;break;
                case 46:value=perspective;break;
            }
            ca.push_back({"",c.index,c.type,value});
        }
        std::sort(ca.begin(),ca.end(),[](auto &a,auto &b){return a.index<b.index;});
        air::SpecializedFunction canonical;
        VERIFY(lib->specialize(name,ca,canonical,why));
        auto record=encode(*lib,name,Op::Graphics,canonical.bindings);
        VERIFY(quartzRecord(record));
        VERIFY(!quartzRecord(encode(*lib,name,Op::Graphics,{})));
        VERIFY(!quartzRecord(encode(*lib,name,Op::Point,canonical.bindings)));
        VERIFY(!quartzRecord(encode(*lib,name,Op::Function,canonical.bindings)));
        VERIFY(!quartzRecord(encode(*lib,name,Op::Graphics,canonical.bindings,{1})));
        for(unsigned i:{0u,1u,2u,4u,5u,6u,7u,8u,15u}) {
            auto wrong=record;
            wrong[i]^=1;
            auto digest=checksum(wrong);
            std::memcpy(wrong.data()+wrong.size()-trailer,digest.data(),digest.size());
            VERIFY(!quartzRecord(wrong));
        }
        auto truncated=record;
        truncated.pop_back();
        VERIFY(!quartzRecord(truncated));
        auto broken=record;
        broken.back()^=1;
        VERIFY(!quartzRecord(broken));
        size_t n=record.size()*4;
#if defined(XMETAL_TRACE_QUARTZCORE_PRESETS)
        QuartzPreset p;
        VERIFY(!quartzPreset(broken,p) && !quartzPreset(truncated,p));
        for (auto [word,value]:std::initializer_list<std::pair<unsigned,unsigned>>{
            {3,246},{header,1},{header+1,49},{header+2,2},{header+3,1},
            {header+6,0},{header+7,53},{header+8,256}}) {
            auto bad=record;
            bad[word]=value;
            auto digest=checksum(bad);
            std::memcpy(bad.data()+bad.size()-trailer,digest.data(),digest.size());
            VERIFY(!quartzPreset(bad,p));
        }
        VERIFY(quartzPreset(record,p));
        log<<"XMQCF1 seq="<<std::dec<<total+1<<" entry="<<p.entry<<std::hex
           <<" present="<<p.present<<" flags="<<p.flags<<" layout="<<p.modes[0]
           <<" image="<<p.modes[1]<<" filter="<<p.modes[2]<<" ops="<<p.operations
           <<" ext="<<p.extensions<<" tag="<<p.tag<<"\n";
        VERIFY(log && output.write(reinterpret_cast<const char *>(record.data()),n));
#else
        VERIFY(write(fd,record.data(),n)==ssize_t(n));
#endif
        ++total;
    }
#if defined(XMETAL_TRACE_QUARTZCORE_PRESETS)
    VERIFY(total==12);
    std::cout<<"PASS 12 host preset fixtures, rejected invalid ordinals, types, padding and missing fields\n";
#else
    VERIFY(!close(fd) && !close(base) && total==12);
    std::cout<<"PASS exact daemon path, host exclusion, no generic capture, private directory, symlink rejection, 12 canonical test scenarios and 15 record rejections per scenario\n";
#endif
    return 0;
}
