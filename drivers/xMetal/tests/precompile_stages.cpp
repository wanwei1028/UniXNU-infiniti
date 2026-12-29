// SPDX-License-Identifier: BSD-2-Clause-Patent
// Replay captured inputs through the exact same public compiler entry points
// as the driver. Verify the finished seed in a new catalog with a fresh cache.
#include "StageProfiles.hpp"
#include "A840VectorReduction.hpp"
#include <chrono>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <iterator>
#include <map>
#include <set>

namespace fs=std::filesystem;
using namespace xmetal::air;
using namespace xmetal::profiles;
using Clock=std::chrono::steady_clock;
constexpr uint32_t chip=XMETAL_A840_CHIP_ID;
static void check(bool ok,const std::string &message)
{
    if (!ok) throw std::runtime_error(message);
}

struct Archive {
    fs::path path;
    std::unique_ptr<Library> lib;
    explicit Archive(const fs::path &p):path(p) { open(); }
    void open()
    {
        std::ifstream file(path,std::ios::binary);
        std::vector<uint8_t> bytes(std::istreambuf_iterator<char>(file),{});
        std::string why;
        lib=Library::open(bytes.data(),bytes.size(),why);
        check(lib && !file.bad(),"Invalid library "+path.string()+" "+why);
    }
};
enum class ComputeKind {
    None, DirectBuffers, Buffers, VectorReduction,
    DirectTextures, ImageblockTextures, MipTextures, Textures
};
struct Sample {
    Digest archive;
    uint32_t ordinal;
    Op op;
    ComputeKind computeKind=ComputeKind::None;
    TextureFormat computeFormat=TextureFormat::RGBA8Unorm;
    uint32_t computeThreads=0;
    ConstantAssignments values;
    Words args;
    std::vector<uint8_t> code;
    int64_t coldUs=0;
    std::vector<v2::ControlByte> controls;
};

static Sample parse(const Words &w)
{
    check(w.size()>=header+trailer && w.size()<=maxWords && w[0]==magic && w[1]==w.size() &&
          w[2]==chip && w[6]<=maxCount && w[7]<=maxParameters &&
          w.size()==header+6*w[6]+w[7]+trailer,"Invalid XFC1 header");
    const auto digest=checksum(w);
    check(!std::memcmp(w.data()+w.size()-trailer,digest.data(),digest.size()),"Corrupt XFC1 capture");
    Sample s{};
    std::memcpy(s.archive.data(),w.data()+8,s.archive.size());
    s.ordinal=w[3];
    s.op=Op(w[5]);
    for (size_t i=header;i<header+6*w[6];i+=6) {
        check(w[i]<=UINT16_MAX && w[i+1]<=UINT8_MAX && (s.values.empty() || s.values.back().index<w[i]),
              "Unsorted or duplicate constant");
        s.values.push_back({{},w[i],ConstantType(w[i+1]),w[i+2],{w[i+3],w[i+4],w[i+5]}});
    }
    s.args.assign(w.begin()+header+6*w[6],w.end()-trailer);
    return s;
}

static void validate(const Sample &s,const Library &lib,uint32_t stage,bool visible=false)
{
    check(s.ordinal<lib.entries().size(),"XFC1 directory ordinal out of range");
    const auto &e=lib.entries()[s.ordinal];
    FunctionInfo info;
    std::string why;
    if (uint32_t(e.stage)!=stage || !lib.reflect(e.name,info,why))
        throw std::runtime_error("Invalid XFC1 entry or stage "+why);
    if (info.constants.empty()) {
        check(s.values.empty() && (visible || s.op!=Op::Function) && s.op!=Op::SpecializedBuffers,
              "Unexpected constants on unspecialized function");
        return;
    }
    SpecializedFunction canonical;
    if (!lib.specialize(e.name,s.values,canonical,why)) throw std::runtime_error("Specialization failed "+why);
    check(canonical.bindings.size()==s.values.size(),"Unexpected constant index");
    for (size_t i=0;i<s.values.size();++i) {
        const auto &a=s.values[i], &b=canonical.bindings[i];
        check(a.index==b.index && a.type==b.type && a.words()==b.words(),"Noncanonical constant payload");
    }
}
static TextureFormat format(uint32_t v)
{
    check(v<=UINT8_MAX,"Invalid texture format");
    return TextureFormat(v);
}
static v2::VisibleLinks links(const Words &args,const std::map<Digest,Archive> &libraries)
{
    v2::VisibleLinks result;
    for (size_t cursor=0;cursor<args.size();) {
        const size_t size=args[cursor++], words=(size+3)/4;
        check(size && size<=4096 && result.size()<16 && words+header<=args.size()-cursor,
              "Invalid visible link length");
        std::string reference(reinterpret_cast<const char *>(args.data()+cursor),size);
        check(reference.find('\0')==std::string::npos,"Invalid visible link name");
        cursor+=words;
        const size_t nested=args[cursor+1];
        check(nested<=args.size()-cursor,"Truncated visible link");
        auto def=parse(Words(args.begin()+cursor,args.begin()+cursor+nested));
        check(def.op==Op::Function && def.args.empty() && args[cursor+4]==uint32_t(Stage::Visible),
              "Invalid visible link profile");
        auto found=libraries.find(def.archive);
        check(found!=libraries.end(),"Missing metallib for visible link");
        auto lib=found->second.lib.get();
        validate(def,*lib,uint32_t(Stage::Visible),true);
        result.push_back({reference,lib->entries()[def.ordinal].name,lib,std::move(def.values)});
        cursor+=nested;
    }
    return result;
}
static std::unique_ptr<Shader> build(const Sample &s,const Library &lib,
                                     const std::map<Digest,Archive> &libraries,std::string &why,
                                     std::vector<v2::ControlByte> &controls)
{
    const auto &e=lib.entries().at(s.ordinal);
    const auto &name=e.name;
    const auto &v=s.values;
    const auto &a=s.args;
    const bool graphics=e.stage==Stage::Vertex || e.stage==Stage::Fragment;
    if (s.op==Op::Linked)
        return lib.compileLinkedGraphics(chip,name,e.stage,v,links(a,libraries),nullptr,why);
    if (s.op==Op::Graphics || s.op==Op::Point || s.op==Op::Compact) {
        check(graphics && a.empty(),"Invalid graphics profile");
        // An empty control key shares the ordinary cache address. Analyze
        // controls on the cold pass so both backboardd and ordinary callers
        // can consume the same immutable record without recompiling.
        if (e.stage==Stage::Fragment && s.op!=Op::Compact)
            return lib.compileControlledFragment(chip,name,v,{},controls,why,s.op==Op::Point);
        if (s.op==Op::Graphics) return lib.compileGraphics(chip,name,e.stage,v,why);
        if (s.op==Op::Point) return lib.compilePointGraphics(chip,name,e.stage,v,why);
        check(v.empty(),"Invalid compact profile");
        return lib.compileCompact(chip,name,e.stage,why);
    }
    check(e.stage==Stage::Kernel,"Invalid compute profile");
    if (s.op==Op::SpecializedBuffers) {
        check(a.empty(),"Bad specialized buffer profile");
        return lib.compileSpecializedBuffers(chip,name,v,why);
    }
    if (s.op==Op::General) {
        constexpr size_t end=5+128+31;
        check(a.size()>=end && a.size()<=end+31*5 && !((a.size()-end)%5) && a[4]<=1,
              "Bad general compute profile");
        std::array<TextureFormat,128> formats{};
        std::array<uint32_t,31> memory{};
        std::transform(a.begin()+5,a.begin()+5+128,formats.begin(),format);
        std::copy(a.begin()+end-31,a.begin()+end,memory.begin());
        ComputeStageInputs inputs;
        for (size_t i=end;i<a.size();i+=5) {
            inputs.push_back({a[i],a[i+1],a[i+2],a[i+3],a[i+4]});
            check(inputs.back().valid(),"Bad stage input");
        }
        return lib.compileGeneralCompute(chip,name,v,{a[0],a[1],a[2]},a[3],formats,memory,a[4],why,inputs);
    }
    if (s.op==Op::Indirect) {
        check(a.size()>=4 && !(a.size()%4),"Bad indirect compute profile");
        std::vector<v2::ArgumentImageFormat> images;
        for (size_t i=4;i<a.size();i+=4) images.push_back({a[i],a[i+1],a[i+2],format(a[i+3])});
        return lib.compileIndirectCompute(chip,name,v,{a[0],a[1],a[2]},a[3],images,why);
    }
    check(a.size()==1,"Missing storage format");
    const auto fmt=format(a[0]);
    switch (s.op) {
    case Op::DirectBuffers: return lib.compileDirectBuffers(chip,name,v,why,fmt);
    case Op::DirectTextures: return lib.compileDirectTextures(chip,name,fmt,v,why);
    case Op::ImageblockTextures: return lib.compileImageblockTextures(chip,name,fmt,v,why);
    case Op::MipTextures: return lib.compileMipTextures(chip,name,fmt,v,why);
    default: throw std::runtime_error("Unknown XFC1 profile");
    }
}

static std::unique_ptr<Shader> buildCompute(const Sample &s,const Library &lib,std::string &why)
{
    const auto &name=lib.entries().at(s.ordinal).name;
    const ConstantAssignments empty;
    switch (s.computeKind) {
    case ComputeKind::DirectBuffers:
        return lib.compileDirectBuffers(chip,name,empty,why,s.computeFormat);
    case ComputeKind::Buffers:
        return lib.compileBuffers(chip,name,why);
    case ComputeKind::VectorReduction:
        return lib.compileVectorReduction(chip,name,s.computeThreads,why);
    case ComputeKind::DirectTextures:
        return lib.compileDirectTextures(chip,name,s.computeFormat,empty,why);
    case ComputeKind::ImageblockTextures:
        return lib.compileImageblockTextures(chip,name,s.computeFormat,empty,why);
    case ComputeKind::MipTextures:
        return lib.compileMipTextures(chip,name,s.computeFormat,empty,why);
    case ComputeKind::Textures:
        return lib.compileTextures(chip,name,s.computeFormat,why);
    case ComputeKind::None:
        break;
    }
    throw std::runtime_error("Unknown compute profile");
}

static int run(int argc,char **argv)
{
    check(argc>=4,"Usage: precompile_stages ROOT (CAPTURE|--plain-graphics|--plain-compute) LIBRARY ...");
    fs::path root=fs::absolute(argv[1]),seed=root/"stages",verify=root/"verify";
    check(fs::is_directory(root) && fs::is_empty(root),"Expected empty output directory");
    std::map<Digest,Archive> libraries;
    for (int i=3;i<argc;++i) {
        Archive obj(argv[i]);
        const auto id=obj.lib->archiveDigest();
        check(obj.lib->enableGraphicsCache(seed.c_str(),{}),"Cannot open stage output");
        libraries.emplace(id,std::move(obj));
    }
    const std::string mode=argv[2];
    const bool plain=mode=="--plain-graphics";
    const bool plainCompute=mode=="--plain-compute";
    std::ifstream input;
    std::vector<Sample> samples;
    if (plain) {
        for (const auto &libEntry:libraries) {
            const auto &digest=libEntry.first;
            const auto &obj=libEntry.second;
            const auto &entries=obj.lib->entries();
            check(entries.size()<=UINT32_MAX,"Invalid entry count");
            for (uint32_t i=0;i<entries.size();++i) {
                const auto &e=entries[i];
                if (e.stage!=Stage::Vertex && e.stage!=Stage::Fragment) continue;
                FunctionInfo info;
                std::string error;
                check(obj.lib->reflect(e.name,info,error) && info.stage==e.stage,"Cannot reflect "+e.name);
                if (!info.constants.empty()) continue;
                Sample sample{};
                sample.archive=digest;
                sample.ordinal=i;
                sample.op=Op::Graphics;
                samples.push_back(std::move(sample));
            }
        }
    } else if (plainCompute) {
        namespace cs=sm8850gpu::compute;
        const ConstantAssignments empty;
        for (const auto &libEntry:libraries) {
            const auto &digest=libEntry.first;
            const auto &obj=libEntry.second;
            const auto &entries=obj.lib->entries();
            check(entries.size()<=UINT32_MAX,"Invalid entry count");
            for (uint32_t i=0;i<entries.size();++i) {
                const auto &e=entries[i];
                if (e.stage!=Stage::Kernel) continue;
                FunctionInfo info;
                std::string error;
                if (!obj.lib->reflect(e.name,info,error) || info.stage!=e.stage || !info.constants.empty())
                    continue;
                auto keep=[&](ComputeKind kind,TextureFormat fmt,uint32_t threads,
                              const Shader &shader,int64_t coldUs,const Library::CacheStats &delta) {
                    check(delta.probes==1 && delta.misses()==1,"Unexpected cold cache hit or bypass");
                    const auto &bin=shader.binary();
                    check(bin.chip_id==chip && bin.code && bin.code_bytes,"Invalid compute shader "+e.name);
                    Sample s{};
                    s.archive=digest;
                    s.ordinal=i;
                    s.computeKind=kind;
                    s.computeFormat=fmt;
                    s.computeThreads=threads;
                    s.coldUs=coldUs;
                    auto ptr=reinterpret_cast<const uint8_t *>(bin.code);
                    s.code.assign(ptr,ptr+bin.code_bytes);
                    samples.push_back(std::move(s));
                };
                std::string detail;
                auto before=Library::threadCacheStats();
                auto start=Clock::now();
                auto direct=obj.lib->compileDirectBuffers(chip,e.name,empty,detail);
                auto elapsed=std::chrono::duration_cast<std::chrono::microseconds>(Clock::now()-start).count();
                auto delta=Library::threadCacheStats()-before;
                if (direct && cs::elementWidth(*direct)!=0) {
                    keep(ComputeKind::DirectBuffers,TextureFormat::RGBA8Unorm,0,*direct,elapsed,delta);
                    if (direct->textureBufferFormat()!=TextureFormat::Invalid) {
                        for (auto fmt:{TextureFormat::BGRA8Unorm,TextureFormat::RGBA32Float}) {
                            detail.clear();
                            before=Library::threadCacheStats();
                            start=Clock::now();
                            auto linear=obj.lib->compileDirectBuffers(chip,e.name,empty,detail,fmt);
                            elapsed=std::chrono::duration_cast<std::chrono::microseconds>(Clock::now()-start).count();
                            delta=Library::threadCacheStats()-before;
                            if (!linear || linear->textureBufferFormat()!=fmt || !cs::elementWidth(*linear)) break;
                            keep(ComputeKind::DirectBuffers,fmt,0,*linear,elapsed,delta);
                        }
                    }
                    continue;
                }
                detail.clear();
                before=Library::threadCacheStats();
                start=Clock::now();
                auto buffers=obj.lib->compileBuffers(chip,e.name,detail);
                elapsed=std::chrono::duration_cast<std::chrono::microseconds>(Clock::now()-start).count();
                delta=Library::threadCacheStats()-before;
                if (buffers) {
                    if (cs::elementWidth(*buffers)!=0)
                        keep(ComputeKind::Buffers,TextureFormat::RGBA8Unorm,0,*buffers,elapsed,delta);
                    continue;
                }
                detail.clear();
                before=Library::threadCacheStats();
                start=Clock::now();
                auto vec=obj.lib->compileVectorReduction(chip,e.name,cs::maxReductionX,detail);
                elapsed=std::chrono::duration_cast<std::chrono::microseconds>(Clock::now()-start).count();
                delta=Library::threadCacheStats()-before;
                if (vec) {
                    if (cs::supportsVector(*vec)) {
                        const auto kind=vec->vectorReduction();
                        const uint32_t minimum=kind==VectorReduction::Texture2D ? cs::localX : 1;
                        keep(ComputeKind::VectorReduction,TextureFormat::Invalid,cs::maxReductionX,*vec,elapsed,delta);
                        for (uint32_t n=cs::maxReductionX/2;n>=minimum;n/=2) {
                            detail.clear();
                            before=Library::threadCacheStats();
                            start=Clock::now();
                            auto small=obj.lib->compileVectorReduction(chip,e.name,n,detail);
                            elapsed=std::chrono::duration_cast<std::chrono::microseconds>(Clock::now()-start).count();
                            delta=Library::threadCacheStats()-before;
                            if (!small || small->vectorReduction()!=kind || !cs::supportsVector(*small)) break;
                            keep(ComputeKind::VectorReduction,TextureFormat::Invalid,n,*small,elapsed,delta);
                        }
                    }
                    continue;
                }
                auto tryTex=[&](TextureFormat fmt) -> std::unique_ptr<Shader> {
                    const struct { ComputeKind kind; } attempts[]{
                        {ComputeKind::DirectTextures},{ComputeKind::ImageblockTextures},
                        {ComputeKind::MipTextures},{ComputeKind::Textures}};
                    for (auto a:attempts) {
                        detail.clear();
                        before=Library::threadCacheStats();
                        start=Clock::now();
                        std::unique_ptr<Shader> p;
                        switch (a.kind) {
                        case ComputeKind::DirectTextures:
                            p=obj.lib->compileDirectTextures(chip,e.name,fmt,empty,detail); break;
                        case ComputeKind::ImageblockTextures:
                            p=obj.lib->compileImageblockTextures(chip,e.name,fmt,empty,detail); break;
                        case ComputeKind::MipTextures:
                            p=obj.lib->compileMipTextures(chip,e.name,fmt,empty,detail); break;
                        case ComputeKind::Textures:
                            p=obj.lib->compileTextures(chip,e.name,fmt,detail); break;
                        default: break;
                        }
                        elapsed=std::chrono::duration_cast<std::chrono::microseconds>(Clock::now()-start).count();
                        delta=Library::threadCacheStats()-before;
                        if (p) {
                            if (!cs::supportsTextures(*p)) return nullptr;
                            keep(a.kind,fmt,0,*p,elapsed,delta);
                            return p;
                        }
                    }
                    return nullptr;
                };
                auto primary=tryTex(TextureFormat::RGBA8Unorm);
                if (!primary) continue;
                const bool mipFilter=primary->textures().mipFilter();
                const bool imageblockFilter=primary->textures().imageblockFilter();
                if (!tryTex(TextureFormat::BGRA8Unorm)) continue;
                if (!mipFilter) (void)tryTex(TextureFormat::RGBA32Float);
                if (imageblockFilter) (void)tryTex(TextureFormat::RGBA16Float);
            }
        }
    } else {
        input.open(argv[2],std::ios::binary);
        check(input && fs::file_size(argv[2])<=maxFileBytes,"Invalid or excessive XFC1 capture");
    }
    size_t functions=0,duplicates=0;
    std::set<Digest> seen;
    while (!plain && !plainCompute && input.peek()!=EOF) {
        uint32_t h[2]{};
        check(bool(input.read(reinterpret_cast<char *>(h),sizeof(h))) &&
              h[0]==magic && h[1]>=header+trailer && h[1]<=maxWords,"Invalid XFC1 prefix");
        Words words(h[1]);
        words[0]=h[0];
        words[1]=h[1];
        check(bool(input.read(reinterpret_cast<char *>(words.data()+2),(words.size()-2)*sizeof(uint32_t))),
              "Truncated XFC1 capture");
        auto sample=parse(words);
        if (!seen.insert(checksum(words)).second) {++duplicates;continue;}
        auto it=libraries.find(sample.archive);
        check(it!=libraries.end(),"Missing matching metallib for record "+std::to_string(seen.size()));
        validate(sample,*it->second.lib,words[4]);
        if (sample.op==Op::Function) {
            check(sample.args.empty(),"Unexpected function profile parameters");
            ++functions;
        } else samples.push_back(std::move(sample));
    }
    check(!input.bad() && (plainCompute || !samples.empty()),"No observed stage compilation in capture");
    std::ofstream report(root/"verification.tsv");
    report<<"library\tordinal\toperation\tconstants\tcode_bytes\tcold_us\tfallback_us\n";
    if (plainCompute && samples.empty()) {
        fs::create_directories(seed);
        fs::permissions(seed,fs::perms::owner_all|fs::perms::group_read|fs::perms::group_exec|
                            fs::perms::others_read|fs::perms::others_exec);
        report.close();
        check(bool(report),"Failed verification report");
        std::cout<<"PASS functions=0 cold=0 fallback=0 identical=0 duplicates=0\n";
        return 0;
    }
    for (bool warm:{false,true}) {
        if (plainCompute && !warm) continue;
        if (warm) {
            size_t count=0;
            for (const auto &file:fs::directory_iterator(seed)) {
                check(!file.is_symlink() && file.is_regular_file() && file.path().extension()==".stage",
                      "Invalid seed directory");
                fs::permissions(file.path(),fs::perms::owner_read|fs::perms::owner_write|
                                fs::perms::group_read|fs::perms::others_read);
                ++count;
            }
            check(plainCompute ? count>=samples.size() : count==samples.size(),
                  "Incomplete stage set or set-associative eviction");
            fs::permissions(seed,fs::perms::owner_all|fs::perms::group_read|fs::perms::group_exec|
                                fs::perms::others_read|fs::perms::others_exec);
            for (auto &[id,obj]:libraries) {
                obj.open();
                check(obj.lib->archiveDigest()==id && obj.lib->enableGraphicsCache(verify.c_str(),{seed.string()}),
                      "Archive changed or fallback unavailable");
            }
        }
        for (auto &s:samples) {
            auto &obj=libraries.at(s.archive);
            const auto before=Library::threadCacheStats();
            auto start=Clock::now();
            std::string why;
            std::vector<v2::ControlByte> controls;
            auto shader=plainCompute ? buildCompute(s,*obj.lib,why) : build(s,*obj.lib,libraries,why,controls);
            const auto elapsed=std::chrono::duration_cast<std::chrono::microseconds>(Clock::now()-start).count();
            const auto delta=Library::threadCacheStats()-before;
            check(shader && shader->binary().chip_id==chip && shader->binary().code && shader->binary().code_bytes,
                  "Failed stage "+std::to_string(s.ordinal)+" "+why);
            const auto &bin=shader->binary();
            auto ptr=reinterpret_cast<const uint8_t *>(bin.code);
            if (!warm) {
                check(delta.probes==1 && delta.misses()==1,"Unexpected cold cache hit or bypass");
                s.controls=std::move(controls);
                s.coldUs=elapsed;
                s.code.assign(ptr,ptr+bin.code_bytes);
            } else {
                check(delta.probes==1 && delta.fallbackHits==1 && bin.code_bytes==s.code.size() &&
                      !std::memcmp(ptr,s.code.data(),s.code.size()),"Fallback did not restore the identical A840 shader for "+obj.lib->entries().at(s.ordinal).name);
                if (!plainCompute) {
                    check(s.controls.size()==controls.size(),"Fragment control count mismatch");
                    for (size_t i=0;i<controls.size();++i) {
                        const auto &a=controls[i], &b=s.controls[i];
                        check(a.index==b.index && a.offset==b.offset && a.value==b.value,
                              "Fragment control metadata mismatch");
                    }
                    if ((s.op==Op::Graphics || s.op==Op::Point) &&
                        obj.lib->entries().at(s.ordinal).stage==Stage::Fragment) {
                        const auto again=Library::threadCacheStats();
                        auto ordinary=obj.lib->lookupCachedControlledFragment(chip,
                            obj.lib->entries().at(s.ordinal).name,s.values,{},nullptr,s.op==Op::Point);
                        const auto hit=Library::threadCacheStats()-again;
                        check(ordinary && hit.probes==1 && hit.fallbackHits==1 &&
                              ordinary->binary().code_bytes==s.code.size() &&
                              !std::memcmp(ordinary->binary().code,s.code.data(),s.code.size()),
                              "Ordinary fragment lookup did not restore the identical shader");
                    }
                }
                report<<obj.path.string()<<'\t'<<s.ordinal<<'\t'
                      <<(plainCompute ? uint32_t(s.computeKind) : uint32_t(s.op))<<'\t'<<s.values.size()
                      <<'\t'<<s.code.size()<<'\t'<<s.coldUs<<'\t'<<elapsed<<'\n';
            }
        }
    }
    report.close();
    check(bool(report) && fs::is_empty(verify) && fs::remove(verify),"Failed verification or private recompile");
    std::cout<<"PASS functions="<<functions<<" cold="<<samples.size()<<" fallback="<<samples.size()
             <<" identical="<<samples.size()<<" duplicates="<<duplicates<<"\n";
    return 0;
}
int main(int argc,char **argv)
{
    try { return run(argc,argv); }
    catch (const std::exception &e) {std::cerr<<e.what()<<'\n';return 1;}
}
