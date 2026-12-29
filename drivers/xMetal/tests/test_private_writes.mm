// SPDX-License-Identifier: BSD-2-Clause-Patent
#import "../xMetalLibrary.h"
#import "../System/Private420.h"
#include "../RecordedWork.hpp"
#include "HostChannel.hpp"
#include <cmath>
#include <algorithm>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
@interface xMetalDevice (Testing)
- (instancetype)initWithSession:(std::shared_ptr<Session>)session;
@end

namespace {
struct Inspect final : Channel {
    HostChannel host;
    unsigned launches=0;
    std::vector<uint32_t> formats;
    void inspect(const NativeAdrenoAbiSubmitBuffer &ib)
    {
        const auto *words=static_cast<const uint32_t *>(host.bo(ib.handle).data);
        uint64_t sampled=0,storage=0;
        uint32_t reads=0,stores=0;
        auto collect=[&](uint64_t addr,uint32_t count) {
            for (uint32_t i=0;i<count;++i) {
                auto *d=reinterpret_cast<const uint32_t *>(host.translate(addr+i*64,64,1));
                if (!(d[2]&0x7fff) || !(d[2]>>15)) continue;
                const auto va=d[0]|(uint64_t(d[1]&0x1ffff)<<32);
                CHECK(host.translate(va,1,3) && (d[6]&0xffffff));
                formats.push_back((d[3]&255) | ((d[4]&0x20)<<3));
            }
        };
        for (size_t i=0;i<ib.bytes/4;) {
            uint32_t hdr=words[i++],type=hdr>>28,n=hdr&(type==4?127:16383);
            CHECK((type==4 || type==7) && i+n<=ib.bytes/4);
            if (type==4) {
                auto reg=(hdr>>8)&0x3ffff;
                if (reg==0xa9e6 || reg==0xa9f8) {
                    CHECK(n==2);
                    (reg==0xa9e6?sampled:storage)=words[i]|(uint64_t(words[i+1])<<32);
                } else if (reg==0xa9ba) reads=words[i];
                else if (reg==0xaa00) stores=words[i];
            } else if (((hdr>>16)&127)==0x33) {
                collect(sampled,reads);
                collect(storage,stores);
                ++launches;
            }
            i+=n;
        }
    }
    explicit Inspect(Events &e) : host(e) { host.allowBatch=host.allowPrivateBuffers=true; }
    IOReturn map(uint32_t t, void **p, uint64_t *n) override { return host.map(t,p,n); }
    IOReturn unmap(uint32_t t, void *p) override { return host.unmap(t,p); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t method,const void *in,size_t len,void *out,size_t bytes) override
    {
        if (method!=NativeAdrenoMethodWaitFence) return host.call(method,in,len,out,bytes);
        NativeAdrenoAbiWaitFence req{};
        CHECK(host.busy && in && len==sizeof(req) && !out && !bytes);
        std::memcpy(&req,in,len);
        CHECK(req.fence==host.events.submissions);
        for (unsigned i=0;i<host.batch.buffer_count;++i) {
            host.program(host.batch.buffers[i],0xa9b3);
            inspect(host.batch.buffers[i]);
        }
        ++host.events.waits;
        host.busy=false;
        return kIOReturnSuccess;
    }
};

void appleColors(NSString *path)
{
    auto dev=MTLCreateSystemDefaultDevice();
    auto queue=[dev newCommandQueue];
    NSError *err=nil;
    auto lib=[dev newLibraryWithURL:[NSURL fileURLWithPath:path] error:&err];
    CHECK(lib && !err);
    auto pipeline=[&](NSString *name) {
        auto p=[dev newComputePipelineStateWithFunction:[lib newFunctionWithName:name] error:&err];
        CHECK(p && !err);
        return p;
    };
    auto write=pipeline(@"writeColor"),sample=pipeline(@"sampleColor");
    auto raw=[dev newBufferWithLength:2048 options:MTLResourceStorageModeShared];
    auto output=[dev newBufferWithLength:1024 options:MTLResourceStorageModeShared];
    for (auto fmt:{MTLPixelFormatR32Float,MTLPixelFormatBGRA8Unorm_sRGB}) {
        auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:8 height:8 mipmapped:NO];
        desc.storageMode=MTLStorageModePrivate;
        desc.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite;
        auto tex=[dev newTextureWithDescriptor:desc];
        CHECK(tex && raw && output);
        for (float red:{-2.f,0.f,0.003f,0.0032f,0.25f,1.f,3.75f}) {
            const float color[]={red,0.5f,0.8f,0.25f};
            auto cmd=[queue commandBuffer];
            for (auto p:{write,sample}) {
                auto e=[cmd computeCommandEncoder];
                [e setComputePipelineState:p];
                [e setTexture:tex atIndex:0];
                if (p==write) [e setBytes:color length:sizeof(color) atIndex:0];
                else [e setBuffer:output offset:0 atIndex:0];
                [e dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
                [e endEncoding];
            }
            auto blit=[cmd blitCommandEncoder];
            [blit copyFromTexture:tex sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0,0,0)
                       sourceSize:MTLSizeMake(8,8,1) toBuffer:raw destinationOffset:0 destinationBytesPerRow:256
                       destinationBytesPerImage:2048];
            [blit endEncoding];
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status==MTLCommandBufferStatusCompleted && !cmd.error);
            for (unsigned i=0;i<64;++i) {
                auto *bytes=static_cast<const uint8_t *>(raw.contents)+(i/8)*256+(i%8)*4;
                auto *rgba=static_cast<const float *>(output.contents)+i*4;
                if (fmt==MTLPixelFormatR32Float) {
                    CHECK(!memcmp(bytes,&red,4) && rgba[0]==red && !rgba[1] && !rgba[2] && rgba[3]==1);
                } else for (unsigned c=0;c<4;++c) {
                    double v=std::clamp(color[c],0.f,1.f);
                    double stored=c==3?v:v<=0.0031308?12.92*v:1.055*pow(v,1./2.4)-0.055;
                    double code=bytes[c==3?3:2-c];
                    CHECK(std::abs(code-stored*255)<=1);
                    double u=code/255;
                    double linear=c==3?u:u<=0.04045?u/12.92:pow((u+0.055)/1.055,2.4);
                    CHECK(std::abs(rgba[c]-linear)<0.002);
                }
            }
        }
    }
    puts("PASS Apple GPU private R32Float and BGRA8 sRGB byte order, transfer, alpha and sampled values");
}

void apple420(NSString *path)
{
    auto dev=MTLCreateSystemDefaultDevice();
    auto queue=[dev newCommandQueue];
    NSError *err=nil;
    auto lib=[dev newLibraryWithURL:[NSURL fileURLWithPath:path] error:&err];
    CHECK(lib && !err);
    auto pipeline=[&](NSString *name) {
        auto p=[dev newComputePipelineStateWithFunction:[lib newFunctionWithName:name] error:&err];
        CHECK(p && !err);
        return p;
    };
    auto encode=pipeline(@"encode420"),decode=pipeline(@"decode420");
    for (unsigned n:{2u,8u,18u,64u}) @autoreleasepool {
        auto texture=[&](MTLPixelFormat fmt,unsigned side) {
            auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:fmt width:side height:side mipmapped:NO];
            desc.storageMode=MTLStorageModeShared;
            desc.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite;
            auto t=[dev newTextureWithDescriptor:desc];
            CHECK(t);
            return t;
        };
        auto rgb=texture(MTLPixelFormatRGBA16Float,n),y=texture(MTLPixelFormatR8Unorm,n);
        auto uv=texture(MTLPixelFormatRG8Unorm,n/2);
        auto region=MTLRegionMake2D(0,0,n,n);
        std::vector<__fp16> input(4*n*n);
        std::vector<uint16_t> expected(4*n*n);
        std::vector<uint8_t> luma(n*n),chroma(n*n/2);
        for (unsigned pass=0;pass<4;++pass) {
            for (unsigned i=0;i<n*n;++i) {
                if (pass && i!=(pass==1?0:pass==2?n*n-1:n+1)) continue;
                for (unsigned c=0;c<3;++c)
                    input[4*i+c]=pass ? float(c==pass-1) : float((i*73+c*127+i*c*17)%257)/256;
                input[4*i+3]=-1;
            }
            [rgb replaceRegion:region mipmapLevel:0 withBytes:input.data() bytesPerRow:8*n];
            auto cmd=[queue commandBuffer];
            for (auto p:{encode,decode}) {
                auto e=[cmd computeCommandEncoder];
                [e setComputePipelineState:p];
                [e setTexture:p==encode?rgb:y atIndex:0];
                [e setTexture:p==encode?y:uv atIndex:1];
                [e setTexture:p==encode?uv:rgb atIndex:2];
                auto groups=((p==encode?n/2:n)+7)/8;
                [e dispatchThreadgroups:MTLSizeMake(groups,groups,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
                [e endEncoding];
            }
            [cmd commit];
            [cmd waitUntilCompleted];
            CHECK(cmd.status==MTLCommandBufferStatusCompleted && !cmd.error);
            auto oldY=luma,oldUV=chroma;
            [y getBytes:luma.data() bytesPerRow:n fromRegion:region mipmapLevel:0];
            [uv getBytes:chroma.data() bytesPerRow:n fromRegion:MTLRegionMake2D(0,0,n/2,n/2) mipmapLevel:0];
            for (unsigned j=0;j<n;j+=2) for (unsigned i=0;i<n;i+=2) {
                bool dirty=false;
                double cb=128,cr=128;
                for (auto k:{j*n+i,j*n+i+1,(j+1)*n+i,(j+1)*n+i+1}) {
                    const auto *v=&input[4*k];
                    double r=v[0],g=v[1],b=v[2];
                    if (v[3]<0) {
                        dirty=true;
                        CHECK(std::abs(luma[k]-255*(0.299*r+0.587*g+0.114*b))<0.501);
                    } else CHECK(luma[k]==oldY[k]);
                    cb+=255*(-0.168736*r-0.331264*g+0.5*b)/4;
                    cr+=255*(0.5*r-0.418688*g-0.081312*b)/4;
                }
                unsigned k=j/2*n+i;
                if (dirty) {
                    CHECK(std::abs(chroma[k]-std::clamp(cb,0.,255.))<0.501);
                    CHECK(std::abs(chroma[k+1]-std::clamp(cr,0.,255.))<0.501);
                } else CHECK(chroma[k]==oldUV[k] && chroma[k+1]==oldUV[k+1]);
            }
            video420::convert(video420::transform(true,video420::Matrix::BT601),luma.data(),n,chroma.data(),n,
                              n,n,reinterpret_cast<uint8_t *>(expected.data()),8*n);
            [rgb getBytes:input.data() bytesPerRow:8*n fromRegion:region mipmapLevel:0];
            CHECK(!memcmp(input.data(),expected.data(),8*n*n));
        }
    }
    puts("PASS Apple GPU 420 luma, chroma, partial writes and exact decoded half pixels");
}
}

int main(int argc,char **argv)
{
    if (argc==3 && !strcmp(argv[2],"apple")) @autoreleasepool {
        apple420(@(argv[1]));
        appleColors([[@(argv[1]) stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"private-writes.metallib"]);
        return 0;
    }
    if (argc!=2) return 2;
    static Events events;
    @autoreleasepool {
        auto ch=std::make_unique<Inspect>(events);
        auto *wire=ch.get();
        std::shared_ptr<Session> session;
        CHECK(!Session::open(std::move(ch),session));
        auto device=[[xMetalDevice alloc] initWithSession:std::move(session)];
        auto queue=[device newCommandQueue];
        auto path=[@(argv[1]) stringByAppendingPathComponent:@"private-writes.metallib"];
        auto data=[NSData dataWithContentsOfFile:path];
        CHECK(data.length);
        auto region=dispatch_data_create(data.bytes,data.length,nullptr,DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        NSError *error=nil;
        auto lib=[device newLibraryWithData:region error:&error];
        CHECK(lib && !error);
        auto pipeline=[&](NSString *name) {
            auto p=[device newComputePipelineStateWithFunction:[lib newFunctionWithName:name] error:&error];
            if (!p) NSLog(@"%@ %@",name,error);
            CHECK(p && !error);
            return p;
        };
        auto write=pipeline(@"writeColor"),update=pipeline(@"updateColor"),sample=pipeline(@"sampleColor");
        auto copy=pipeline(@"copyColor");
        // Non-IOSurface YCBCR8_420_2P (500) must be rejected (matches real Apple Metal
        // and prevents CoreRE VideoLightSpillGenerator::WarmUp from hitting MPS abort).
        for (unsigned n:{8u,128u}) for (bool optimized:{true,false}) @autoreleasepool {
            auto d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormat(500) width:n height:n mipmapped:NO];
            d.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite;
            d.storageMode=MTLStorageModePrivate;
            d.allowGPUOptimizedContents=optimized;
            CHECK(![device newTextureWithDescriptor:d]);
            auto plan=[device heapTextureSizeAndAlignWithDescriptor:d];
            CHECK(!plan.size && !plan.align);
        }
        for (auto format:{MTLPixelFormatBGRA8Unorm_sRGB,MTLPixelFormatR32Float})
        for (unsigned n:{8u,128u}) for (bool optimized:{true,false}) @autoreleasepool {
            auto d=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:n height:n mipmapped:NO];
            d.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite;
            d.storageMode=MTLStorageModePrivate;
            d.allowGPUOptimizedContents=optimized;
            auto t=[device newTextureWithDescriptor:d];
            CHECK(t && t.backing && t.pixelFormat==format && t.storageMode==MTLStorageModePrivate && t.usage==3);
            CHECK(t.bytesPerRow>=n*4 && t.allocatedSize>=n*t.bytesPerRow);
            CHECK(!t.privateLuma && !t.privateChroma);
            auto plan=[device heapTextureSizeAndAlignWithDescriptor:d];
            CHECK(plan.size && plan.align && plan.size>=t.allocatedSize);
            for (auto type:{MTLHeapTypeAutomatic,MTLHeapTypePlacement}) @autoreleasepool {
                auto hd=[MTLHeapDescriptor new];
                hd.storageMode=MTLStorageModePrivate;
                hd.type=type;
                hd.size=plan.size;
                auto heap=[device newHeapWithDescriptor:hd];
                auto h=type==MTLHeapTypeAutomatic ? [heap newTextureWithDescriptor:d] : [heap newTextureWithDescriptor:d offset:0];
                CHECK(h && h.heap==heap && heap.usedSize==plan.size && h.allocatedSize==plan.size);
            }
            auto output=[device newBufferWithLength:n*n*16 options:0];
            auto other=[device newTextureWithDescriptor:d];
            for (auto p:{write,update,sample,copy}) {
                wire->formats.clear();
                auto before=wire->launches;
                auto cmd=[queue commandBuffer];
                auto e=[cmd computeCommandEncoder];
                [e setComputePipelineState:p];
                [e setTexture:t atIndex:0];
                const float color[]={0.1f,0.25f,0.5f,0.75f};
                if (p==write) [e setBytes:color length:sizeof(color) atIndex:0];
                if (p==sample) [e setBuffer:output offset:0 atIndex:0];
                if (p==copy) [e setTexture:other atIndex:1];
                if (p==update) [e dispatchThreads:MTLSizeMake(n,n,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
                else [e dispatchThreadgroups:MTLSizeMake(n/8,n/8,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
                [e endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                if (cmd.error) NSLog(@"%lu %u %d %@ %@",format,n,optimized,p,cmd.error);
                CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted);
                uint32_t fmt=format==MTLPixelFormatR32Float ? 0x4a : 0x30;
                uint32_t sampled=fmt | (format==MTLPixelFormatBGRA8Unorm_sRGB ? 0x100 : 0);
                std::vector<uint32_t> expected{p==sample || p==copy ? sampled : fmt};
                if (p==copy) expected.push_back(fmt);
                CHECK(wire->formats==expected);
                CHECK(wire->launches-before==1u);
            }
            if (n==128 && optimized) {
                wire->formats.clear();
                auto before=wire->launches;
                auto cmd=[queue commandBuffer];
                auto e=[cmd computeCommandEncoder];
                [e setComputePipelineState:copy];
                [e setTexture:t atIndex:0];
                [e setTexture:other atIndex:1];
                [e dispatchThreadgroups:MTLSizeMake(n/16,n/64,1) threadsPerThreadgroup:MTLSizeMake(16,64,1)];
                [e endEncoding];
                [cmd commit];
                [cmd waitUntilCompleted];
                if (cmd.error) NSLog(@"16x64x1 %lu %@",format,cmd.error);
                CHECK(!cmd.error && cmd.status==MTLCommandBufferStatusCompleted);
                uint32_t fmt=format==MTLPixelFormatR32Float ? 0x4a : 0x30;
                uint32_t sampled=fmt | (format==MTLPixelFormatBGRA8Unorm_sRGB ? 0x100 : 0);
                CHECK((wire->formats==std::vector<uint32_t>{sampled,fmt}));
                CHECK(wire->launches-before==1u);
            }
        }
        CHECK(events.waits==events.submissions);
    }
    puts("PASS private R32Float, BGRA8 sRGB write/read-write/sample/16x64x1 and non-IOSurface 500 rejection");
}
