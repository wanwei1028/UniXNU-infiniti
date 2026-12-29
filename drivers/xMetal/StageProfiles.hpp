// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
#include "xMetalAir.hpp"
#include <CommonCrypto/CommonDigest.h>
#include <algorithm>
#include <cstring>
#include <stdexcept>

namespace xmetal::profiles {
// XFC1 is a bounded stream of little-endian uint32_t records. An ordinal
// is meaningful only in the exact selected thin archive. Each record has a
// SHA-256 trailer to detect truncated, mixed or damaged captures.
enum class Op : uint32_t {
    Function=1, Graphics, Point, Compact, DirectBuffers, SpecializedBuffers,
    DirectTextures, ImageblockTextures, MipTextures, General, Indirect, Linked
};
using Words=std::vector<uint32_t>;
using Digest=std::array<uint8_t,32>;
constexpr uint32_t magic=0x31434658, header=16, trailer=8;
constexpr uint32_t maxCount=65536, maxParameters=16384;
constexpr size_t maxWords=header+6*maxCount+maxParameters+trailer;
constexpr size_t maxFileBytes=8u<<20;
inline Digest checksum(const Words &words)
{
    Digest result{};
    CC_SHA256(words.data(),CC_LONG((words.size()-trailer)*sizeof(uint32_t)),result.data());
    return result;
}
inline Words encode(const air::Library &lib,const std::string &symbol,Op op,
                    const air::ConstantAssignments &values,const Words &params={})
{
    const auto &entries=lib.entries();
    const auto found=std::find_if(entries.begin(),entries.end(),[&](const auto &e){return e.name==symbol;});
    if (found==entries.end() || entries.size()>UINT32_MAX || values.size()>maxCount ||
        params.size()>maxParameters) throw std::invalid_argument("Invalid xMetal stage profile");
    const auto length=header+values.size()*6+params.size()+trailer;
    Words words{magic,uint32_t(length),XMETAL_A840_CHIP_ID,uint32_t(found-entries.begin()),
                uint32_t(found->stage),uint32_t(op),uint32_t(values.size()),uint32_t(params.size())};
    words.reserve(length);
    words.resize(header);
    const auto archive=lib.archiveDigest();
    std::memcpy(words.data()+8,archive.data(),archive.size());
    for (const auto &v:values) {
        if (!v.name.empty() || v.index>UINT16_MAX)
            throw std::invalid_argument("Expected canonical indexed constants");
        words.insert(words.end(),{v.index,uint32_t(v.type),v.bits,v.extra[0],v.extra[1],v.extra[2]});
    }
    words.insert(words.end(),params.begin(),params.end());
    words.resize(length);
    const auto digest=checksum(words);
    std::memcpy(words.data()+length-trailer,digest.data(),digest.size());
    return words;
}
// The visible symbol may have an alias. Its original archive, function and
// full canonical assignments are encoded separately from that reference.
inline Words linkedParams(const air::v2::VisibleLinks &definitions)
{
    Words words;
    if (definitions.empty() || definitions.size()>16) throw std::invalid_argument("Invalid visible links");
    for (const auto &link:definitions) {
        if (!link.sourceLibrary || link.reference.empty() || link.reference.size()>4096)
            throw std::invalid_argument("Invalid visible reference");
        const auto nested=encode(*link.sourceLibrary,link.function,Op::Function,link.constants);
        const size_t count=(link.reference.size()+3)/4;
        if (words.size()+1+count+nested.size()>maxParameters)
            throw std::invalid_argument("Excessive visible profile");
        words.push_back(uint32_t(link.reference.size()));
        const size_t start=words.size();
        words.resize(start+count);
        std::memcpy(words.data()+start,link.reference.data(),link.reference.size());
        words.insert(words.end(),nested.begin(),nested.end());
    }
    return words;
}
inline Words generalParams(const std::array<uint32_t,3> &local,uint32_t simd,bool partial,
                           const std::array<air::TextureFormat,128> &formats,
                           const std::array<uint32_t,31> &threadgroup,
                           const air::ComputeStageInputs &stageInputs)
{
    Words words{local[0],local[1],local[2],simd,uint32_t(partial)};
    for (const auto &fmt:formats) words.push_back(uint32_t(fmt));
    words.insert(words.end(),threadgroup.begin(),threadgroup.end());
    for (const auto &input:stageInputs)
        words.insert(words.end(),{input.attribute,input.buffer,input.offset,input.stride,input.lanes});
    return words;
}
inline Words indirectParams(const std::array<uint32_t,3> &local,uint32_t simd,
                            const std::vector<air::v2::ArgumentImageFormat> &images)
{
    Words words{local[0],local[1],local[2],simd};
    for (const auto &img:images)
        words.insert(words.end(),{img.buffer,img.index,img.offset,uint32_t(img.format)});
    return words;
}
}
