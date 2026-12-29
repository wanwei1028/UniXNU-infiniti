// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#import <Foundation/Foundation.h>
#include "xMetalArchive.hpp"
#include <mach-o/loader.h>
#include <exception>
#include <map>
#include <string>
#include <string_view>

namespace {
namespace binaryArchive {
using View=std::string_view;
struct Invalid : std::exception {};
void require(bool valid) { if (!valid) throw Invalid{}; }

// All fields in this GPU64 format are little-endian and may be unaligned.
struct Reader {
    View bytes;
    View take(size_t n) {
        require(n<=bytes.size());
        auto part=bytes.substr(0,n);
        bytes.remove_prefix(n);
        return part;
    }
    template<class T> T read() {
        T v;
        std::memcpy(&v,take(sizeof(T)).data(),sizeof(T));
        return v;
    }
    uint32_t word() { return read<uint32_t>(); }
    uint64_t wide() { return read<uint64_t>(); }
    void expect(View tag) { require(take(tag.size())==tag); }
    View field(View tag) { expect(tag); return take(read<uint16_t>()); }
    Reader block() {
        auto size=word();
        require(size>=8);
        return {take(size-4)};
    }
    View name() {
        auto n=bytes.find('\0');
        require(n && n!=View::npos);
        auto s=take(n+1);
        for (unsigned char c:s.substr(0,n)) require(c>32 && c!=127);
        require([[NSString alloc] initWithBytes:s.data() length:n encoding:NSUTF8StringEncoding]!=nil);
        return s;
    }
    void finish() { require(bytes.empty()); }
    void end() { expect("ENDT"); finish(); }
    void padding(size_t n) { for (char c:take(n)) require(!c); }
};

struct Function {
    View name,hash,constants;
    uint8_t stage;
    uint16_t index;
    uint8_t type;
    void readConstants(Reader &block) {
        if (block.bytes.substr(0,4)!="CNST") return;
        constants=block.field("CNST");
        Reader list{constants};
        require(list.read<uint16_t>()==1);
        list.name();
        type=list.read<uint8_t>();
        index=list.read<uint16_t>();
        require(xmetal::air::constantPayloadBytes(xmetal::air::ConstantType(type)) && list.read<uint8_t>()==1);
        list.finish();
    }
};

// A specialized directory pairs a source declaration with one named or aliased module.
void specialization(Reader table,size_t offset,const Function &source,const Function &variant,bool alias)
{
    require(table.word()==1);
    auto record=table.block();
    table.finish();
    record.expect("SBUF");
    Reader airc{record.take(record.word())};
    record.end();
    airc.padding((-offset)&15);
    auto data=airc.bytes;
    auto target=[&](size_t p) {
        require(p<=data.size());
        auto delta=Reader{data.substr(p)}.word();
        require(delta>=4 && delta%4==0 && delta<=data.size()-p);
        return p+delta;
    };
    auto field=[&](size_t p,unsigned index,unsigned width,bool optional=false) -> size_t {
        auto delta=Reader{data.substr(p)}.read<int32_t>();
        auto vt=int64_t(p)-delta;
        require(vt>=0 && size_t(vt)<=data.size());
        Reader layout{data.substr(vt)};
        require(layout.read<uint16_t>()==10);
        auto size=layout.read<uint16_t>();
        layout.take(2*index);
        auto off=layout.read<uint16_t>();
        require(size<=data.size()-p);
        if (!off && optional) return 0;
        require(off>=4 && off+width<=size);
        return p+off;
    };
    auto symbol=[&](size_t field,View name) {
        Reader s{data.substr(target(field))};
        require(s.word()==name.size()-1);
        s.expect(name);
    };
    auto root=target(0);
    require(data.substr(4,4)=="AIRC" && data[field(root,1,1)]==1);
    Reader version{data.substr(field(root,0,12))};
    require(!version.word() && version.word()==1 && !version.word());
    auto fn=target(field(root,2,4));
    symbol(field(fn,0,4),source.name);
    auto renamed=field(fn,1,4,true);
    require(alias==!renamed);
    if (renamed) symbol(renamed,variant.name);
    auto list=target(field(fn,2,4));
    require(!source.constants.empty() && Reader{data.substr(list)}.word()==1);
    auto item=target(list+4), slot=field(item,0,2,true);
    require(source.index==(slot ? Reader{data.substr(slot)}.read<uint16_t>() : 0) &&
            uint8_t(data[field(item,1,1)])==source.type);
    auto size=xmetal::air::constantPayloadBytes(xmetal::air::ConstantType(source.type));
    require(size && data.size()-target(field(item,2,4))==size);
}

using Key=std::pair<size_t,View>;
struct Catalog {
    std::map<Key,Function> functions;
    std::map<View,Function> base;
    std::vector<Function> sources;

    // selectLibrary validates the full indexed snapshot, including UUIDs, AIR
    // digests and SPCI/AIRC. Its public catalog hides the ALIS rows needed here.
    void airLibrary(size_t index,View bytes,bool specialized) {
        Reader file{bytes};
        file.expect("MTLB");
        require(file.word()==0x00020001 && file.word()==0x82000009 && file.word()==27);
        file.take(16);
        auto directory=file.wide(),offset=file.wide(),length=file.wide();
        file.take(32);
        auto count=file.word();
        Reader records{file.take(directory)},pub{bytes.substr(offset,length)};
        require(count && (specialized ? count==2 : base.empty()));
        file.expect(specialized ? "HSRP" : "HDYN");
        Function source{};
        for (uint32_t i=0;i<count;++i) {
            auto record=records.block();
            const bool alias=specialized && i==1;
            Reader names{record.field(alias ? "ALIS" : "NAME")};
            Function f{};
            f.name=names.name();
            if (alias) names.expect(source.name);
            names.finish();
            f.stage=Reader{record.field("TYPE")}.read<uint8_t>();
            f.hash=record.field("HASH");
            f.constants=pub.block().bytes;
            if (alias) {
                require(f.stage==source.stage && f.name!=source.name && f.constants=="ENDT");
            } else if (specialized) {
                source=f;
                sources.push_back(f);
                continue;
            } else require(base.emplace(f.name,f).second);
            require(functions.emplace(Key{index,f.hash},f).second);
        }
        records.finish(); pub.finish();
    }

    void library(size_t index,View uuid,View bytes) {
        Reader file{bytes};
        file.expect("MTLB");
        require(file.word()==0x00020001 && file.word()==0x82800009 && file.word()==27 &&
                file.wide()==bytes.size() && file.wide()==88);
        auto directory=file.wide();
        Reader regions{file.take(48)};
        auto count=file.word();
        Reader functionsTable{file.take(directory)};
        Reader dynamic{file.field("HDYN")},spec{};
        bool specialized=file.bytes.substr(0,4)=="SLST";
        if (specialized) spec.bytes=file.field("SLST");
        require(count && (specialized ? count==2 : base.empty()) && file.field("UUID")==uuid);
        file.expect("ENDT");
        auto region=[&](Reader &descriptor) -> Reader {
            require(descriptor.wide()==bytes.size()-file.bytes.size());
            return {file.take(descriptor.wide())};
        };
        Reader pub=region(regions),priv=region(regions);
        region(regions).finish(); // 0x80 has no AIR payload.
        Reader identity=region(dynamic);
        dynamic.finish();
        Reader name{identity.field("NAME")};
        name.name(); name.finish(); identity.end();
        auto publicSize=pub.bytes.size(), privateSize=priv.bytes.size();
        Function source{};
        for (uint32_t i=0;i<count;++i) {
            auto record=functionsTable.block();
            bool variant=specialized && i==1;
            bool alias=variant && record.bytes.substr(0,4)=="ALIS";
            Reader names{record.field(alias ? "ALIS" : "NAME")};
            Function f{};
            f.name=names.name();
            if (alias) names.expect(source.name);
            names.finish();
            auto type=record.field("TYPE");
            require(type.size()==1 && (type[0]==0 || type[0]==1 || type[0]==4));
            f.stage=type[0];
            f.hash=record.field("HASH");
            require(f.hash.size()==32 && f.hash.find_first_not_of('\0')!=View::npos);
            Reader offsets{record.field("OFFT")};
            require(offsets.wide()==publicSize-pub.bytes.size() && offsets.wide()==privateSize-priv.bytes.size() &&
                    offsets.wide()==UINT64_MAX);
            offsets.finish();
            Reader version{record.field("VERS")};
            require(version.word()==0x90002 && version.word()==0x10004);
            version.finish();
            auto block=pub.block();
            f.readConstants(block);
            block.end(); priv.block().end();
            if (variant) {
                require(f.stage==source.stage && f.name!=source.name && f.constants.empty());
                Reader link{record.field("SPCI")};
                require(!link.read<uint8_t>());
                link.expect(source.hash);
                require(link.wide()==4);
                link.finish();
                auto start=bytes.size()-file.bytes.size();
                specialization(region(spec),start,source,f,alias);
                spec.finish();
            } else if (specialized) {
                source=f;
                sources.push_back(f);
            } else require(base.emplace(f.name,f).second);
            record.end();
            if (!specialized || variant) require(functions.emplace(Key{index,f.hash},f).second);
        }
        functionsTable.finish(); pub.finish(); priv.finish(); file.finish();
    }
};

struct Section {
    size_t start=0,size=0;
    bool contains(size_t off,size_t n) const {
        return n && off>=start && off-start<size && n<=size-(off-start);
    }
};

// The UUID index describes all declarations. Only AIR_MODULE selects archived
// functions. Keep its order and multiplicity even when variants share a name.
NSArray<NSString *> *entries(NSData *snapshot)
{
    View bytes{static_cast<const char *>(snapshot.bytes),snapshot.length};
    Reader file{bytes};
    auto header=file.read<mach_header_64>();
    require(header.ncmds==12 && !header.flags && !header.reserved);
    Reader commands{file.take(header.sizeofcmds)};
    auto segment=[&](const char *name,size_t offset) {
        auto s=commands.read<segment_command_64>();
        require(s.cmd==LC_SEGMENT_64 && !std::strncmp(s.segname,name,16) &&
                s.cmdsize==sizeof(s)+sizeof(section_64)*s.nsects && s.fileoff==offset &&
                s.vmaddr==offset && s.vmsize==s.filesize && s.filesize<=bytes.size()-offset);
        return s;
    };
    auto air=segment("__AIR_DATA",0);
    require(!air.nsects && air.filesize>=bytes.size()-file.bytes.size());
    Reader notes{file.take(air.filesize-(bytes.size()-file.bytes.size()))};
    struct Table { size_t offset,count; };
    auto note=[&](const char *name) {
        auto cmd=commands.read<note_command>();
        require(cmd.cmd==LC_NOTE && cmd.cmdsize==sizeof(cmd) && !std::strncmp(cmd.data_owner,name,16) &&
                cmd.offset==air.filesize-notes.bytes.size() && cmd.size==16);
        return Table{notes.wide(),notes.wide()};
    };
    auto libs=note("AIR_METALLIB"),modules=note("AIR_MODULE"),descriptors=note("AIR_DESCRIPTOR");
    auto objects=note("AIR_OBJECT"),indices=note("AIR_OBJECT_INDEX"),pipelines=note("AIR_PIPELINE");
    auto hashes=note("AIR_HASHES"),strings=note("AIR_STRTABLE");
    auto table=[&](Table t,size_t stride) -> Reader {
        require(t.offset==(t.count ? air.filesize-notes.bytes.size() : 0) && t.count<=notes.bytes.size()/stride);
        return {notes.take(t.count*stride)};
    };
    auto libraries=table(libs,40),moduleTable=table(modules,40),descriptorTable=table(descriptors,56);
    auto objectTable=table(objects,36),indexTable=table(indices,24);
    require(hashes.offset>=pipelines.offset && pipelines.count<=notes.bytes.size()/8);
    const bool compute=pipelines.count && hashes.offset-pipelines.offset==8*pipelines.count;
    if (compute) require(!indices.count && modules.count==libs.count && objects.count==modules.count);
    auto pipelineTable=table(pipelines,compute ? 8 : 12);
    require(libs.count && modules.count && descriptors.count && objects.count && hashes.count==2 &&
            hashes.offset==air.filesize-notes.bytes.size() && notes.wide()==modules.count);
    Reader keys{notes.take(modules.count*128)};
    require(notes.wide()==modules.count);
    Reader values{notes.take(modules.count*128)};
    table(strings,1);
    require(notes.bytes.size()<16);
    notes.padding(notes.bytes.size());

    auto text=segment("__TEXT",air.filesize);
    require(text.filesize==file.bytes.size());
    std::map<std::string,Section> sections;
    for (unsigned i=0;i<text.nsects;++i) {
        auto s=commands.read<section_64>();
        require(!std::memcmp(s.segname,text.segname,16) && s.addr==s.offset && s.align==4 &&
                s.offset==bytes.size()-file.bytes.size() && !(s.offset%16) && s.size);
        std::string label(s.sectname,strnlen(s.sectname,16));
        require(sections.emplace(label,Section{s.offset,s.size}).second);
        file.take(s.size);
    }
    file.finish();
    auto build=commands.read<build_version_command>();
    require(build.cmd==LC_BUILD_VERSION && build.platform==PLATFORM_IOS &&
            build.cmdsize==sizeof(build)+sizeof(build_tool_version)*build.ntools);
    commands.take(build.cmdsize-sizeof(build));
    auto uuid=commands.read<uuid_command>();
    require(uuid.cmd==LC_UUID && uuid.cmdsize==sizeof(uuid));
    commands.finish();

    Catalog catalog;
    std::map<Key,std::string> kernels;
    std::map<size_t,size_t> spans;
    require(!compute || sections.count("__compute"));
    auto section=sections.at("__metallib");
    Reader payload{bytes.substr(section.start,section.size)};
    const bool renderAIR=!compute && payload.bytes.size()>10 && payload.bytes[10]==0;
    xmetal::air::LibrarySlice original{};
    if (renderAIR) {
        require(indices.count==objects.count && objects.count==2*pipelines.count);
        require(xmetal::air::selectLibrary(static_cast<const uint8_t *>(snapshot.bytes),bytes.size(),
                                          bytes.size(),original) && original.offset);
    }
    View previous;
    for (size_t i=0;i<libs.count;++i) {
        auto id=libraries.take(16);
        auto off=libraries.wide(),length=libraries.wide();
        require(previous<id && !libraries.wide() && section.contains(off,length) && !(off%16));
        previous=id;
        if (compute || renderAIR) require(spans.emplace(off,length).second);
        if (renderAIR) {
            catalog.airLibrary(i,bytes.substr(off,length),off!=original.offset);
        } else if (compute) {
            const auto *data=reinterpret_cast<const uint8_t *>(bytes.data()+off);
            xmetal::air::Entry kernel;
            require(xmetal::air::readStitchedKernel(data,length,id,kernel));
            auto hash=bytes.substr(off+kernel.digestOffset,32);
            require(kernels.emplace(Key{i,hash},std::move(kernel.name)).second);
        } else {
            require(off==section.start+section.size-payload.bytes.size());
            catalog.library(i,id,payload.take(length));
            payload.padding((-length)&15);
        }
    }
    for (auto [off,length]:spans) {
        require(off==section.start+section.size-payload.bytes.size());
        payload.take(length);
        payload.padding((-length)&15);
    }
    payload.finish();
    for (const auto &source:catalog.sources) {
        auto &f=catalog.base.at(source.name);
        require(f.stage==source.stage && f.hash==source.hash && f.constants==source.constants);
    }
    auto result=[NSMutableArray<NSString *> array];
    std::vector<View> locations;
    std::vector<uint8_t> stages;
    std::vector<bool> located(renderAIR ? modules.count : 0);
    previous={};
    for (size_t i=0;i<modules.count;++i) {
        auto hash=moduleTable.take(32);
        Key key{moduleTable.wide(),hash};
        require(hash>previous && keys.take(32)==hash);
        previous=hash;
        keys.take(80);
        require(keys.word()==i && keys.word()==i+1);
        keys.take(8);
        values.take(112);
        if (compute || renderAIR) locations.push_back(values.bytes.substr(0,16));
        auto code=values.word(),size=values.word(),reflection=values.word(),length=values.word();
        require(sections.at("__reflection").contains(reflection,length));
        if (compute) {
            require(sections.at("__compute").contains(code,size));
            auto name=[NSString stringWithUTF8String:kernels.at(key).c_str()];
            require(name!=nil);
            [result addObject:name];
        } else {
            auto &f=catalog.functions.at(key);
            if (renderAIR) {
                require(f.stage<=1);
                stages.push_back(f.stage);
            }
            require(sections.at(f.stage==0 ? "__vertex" : f.stage==1 ? "__fragment" : "__visible").contains(code,size));
            [result addObject:[NSString stringWithUTF8String:f.name.data()]];
        }
    }
    while (!descriptorTable.bytes.empty()) {
        descriptorTable.take(32);
        auto off=descriptorTable.wide(),size=descriptorTable.wide();
        require(sections.at("__descriptor").contains(off,size));
        auto alignment=descriptorTable.wide();
        if (renderAIR) require(alignment==16 && !(off%16) && size>=8 && bytes.substr(off+4,4)=="AIRP");
    }
    using Pair=std::pair<uint32_t,uint32_t>;
    struct Binding { Pair modules; uint32_t descriptor; };
    std::vector<Pair> pairs;
    std::vector<Binding> bindings;
    while (!indexTable.bytes.empty()) {
        auto module=indexTable.word(),peer=indexTable.word();
        require(module<modules.count && peer<modules.count);
        if (renderAIR) {
            require(stages[module]!=stages[peer]);
            pairs.emplace_back(module,peer);
        }
        indexTable.take(16);
    }
    for (size_t i=0;i<objects.count;++i) {
        auto index=objectTable.word(),desc=objectTable.word();
        if (compute) require(index==i &&
                             objectTable.bytes.substr(0,16)==locations.at(index));
        if (renderAIR) {
            const auto pair=pairs.at(index);
            bindings.push_back({pair,desc});
            const auto module=pair.first;
            const auto location=objectTable.bytes.substr(0,16);
            require(location.substr(8)==locations[module].substr(8));
            if (location==locations[module]) located[module]=true;
        }
        auto off=objectTable.word(),size=objectTable.word();
        auto refl=objectTable.word(),length=objectTable.word();
        require(desc<descriptors.count && refl==objectTable.word() && length==objectTable.word() &&
                sections.at("__reflection").contains(refl,length));
        auto flags=objectTable.word();
        if (renderAIR) require(flags==4 &&
            sections.at(stages[bindings.back().modules.first] ? "__fragment" : "__vertex").contains(off,size));
        else if (compute) require(!flags);
        else if (!flags) require(index<modules.count && sections.at("__visible").contains(off,size));
        else require(flags==4 && index<indices.count &&
                     (sections.at("__vertex").contains(off,size) || sections.at("__fragment").contains(off,size)));
    }
    for (bool found:located) require(found);
    std::vector<bool> referenced(compute || renderAIR ? objects.count : 0);
    while (!pipelineTable.bytes.empty()) {
        if (compute) {
            require(pipelineTable.word()==1);
            referenced.at(pipelineTable.word())=true;
        } else {
            require(!pipelineTable.word());
            auto vertex=pipelineTable.word(),fragment=pipelineTable.word();
            require(vertex<objects.count && fragment<objects.count);
            if (renderAIR) {
                auto [v,f]=bindings[vertex].modules;
                require(stages[v]==0 && bindings[fragment].modules==Pair{f,v} &&
                        bindings[vertex].descriptor==bindings[fragment].descriptor);
                referenced[vertex]=referenced[fragment]=true;
            }
        }
    }
    for (bool used:referenced) require(used);
    return [result copy];
}
} // namespace binaryArchive
} // namespace
