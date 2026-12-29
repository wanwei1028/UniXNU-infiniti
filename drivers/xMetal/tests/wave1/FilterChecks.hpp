// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once

namespace {
auto filterPipeline(Device d, id<MTLFunction> fn, NSUInteger width, NSError **error)
{
    auto pd=[MTLComputePipelineDescriptor new];
    pd.computeFunction=fn;
    pd.requiredThreadsPerThreadgroup=MTLSizeMake(width,32,1);
    pd.maxTotalThreadsPerThreadgroup=width*32;
    return [d newComputePipelineStateWithDescriptor:pd options:MTLPipelineOptionNone reflection:nullptr error:error];
}

bool filterCopy(Device d, Library lib, bool offset, FILE *csv, unsigned taps=0)
{
    constexpr unsigned width=192,height=96,pitch=width+16;
    constexpr uint32_t guard=0xdeadbeef;
    const unsigned x0=offset ? 32 : 0, y0=x0;
    auto name=taps ? [NSString stringWithFormat:@"compute_simd_blur_%u",taps] : @"blur_copy_compute";
    auto fn=[lib newFunctionWithName:name];
    if (!fn) return false;
    NSError *error=nil;
    auto pso=filterPipeline(d,(id)fn,32,&error);
    if (!pso || error || pso.maxTotalThreadsPerThreadgroup<1024) {
        std::fprintf(stderr,"%s PSO max threads %lu %s\n",name.UTF8String,
                     (unsigned long)pso.maxTotalThreadsPerThreadgroup,error.description.UTF8String ?: "");
        return false;
    }
    auto format=offset ? MTLPixelFormatBGRA8Unorm : MTLPixelFormatRGBA8Unorm;
    auto desc=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:width height:height mipmapped:NO];
    desc.storageMode=MTLStorageModeShared;
    desc.usage=MTLTextureUsageShaderRead;
    auto src=[d newTextureWithDescriptor:desc];
    desc.usage=MTLTextureUsageShaderWrite;
    auto dst=[d newTextureWithDescriptor:desc];
    if (!src || !dst) return false;
    std::vector<uint32_t> input(pitch*height,guard), result(input);
    for (unsigned y=0;y<height;++y) for (unsigned x=0;x<width;++x)
        input[y*pitch+x]=0xff000000u | ((x^y)<<16) | (y<<8) | x;
    const auto region=MTLRegionMake2D(0,0,width,height);
    [src replaceRegion:region mipmapLevel:0 withBytes:input.data() bytesPerRow:pitch*4];
    [dst replaceRegion:region mipmapLevel:0 withBytes:result.data() bytesPerRow:pitch*4];
    alignas(16) uint32_t args[48]{};
    args[26]=width; args[27]=height;
    args[28]=0x00200020;
    args[29]=0x3c000000;
    args[30]=args[31]=args[36]=args[37]=args[40]=args[41]=0x3f800000;
    args[42]=x0/32; args[43]=y0/32;
    auto cmd=[[d newCommandQueue] commandBuffer];
    auto enc=[cmd computeCommandEncoder];
    if (!enc) return false;
    [enc setComputePipelineState:pso];
    [enc setTexture:src atIndex:0];
    [enc setTexture:dst atIndex:1];
    if (taps) {
        const uint16_t params[]={0,0,0,0,uint16_t(offset?0:32),uint16_t(offset?32:0),32,32,uint16_t(!offset),0x3c00};
        uint16_t weights[27]{};
        weights[taps-1]=0x3c00;
        [enc setBytes:params length:sizeof(params) atIndex:0];
        [enc setBytes:weights length:taps*2 atIndex:1];
    } else [enc setBytes:args length:sizeof(args) atIndex:0];
    [enc setImageblockWidth:32 height:32];
    const unsigned columns=taps ? width-32 : width-x0, rows=taps ? height-32 : height-y0;
    [enc dispatchThreadgroups:MTLSizeMake(columns/32,rows/32,1)
        threadsPerThreadgroup:MTLSizeMake(32,32,1)];
    [enc endEncoding];
    const auto start=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    [cmd commit];
    const auto submit=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    [cmd waitUntilCompleted];
    const auto done=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    if (cmd.status!=MTLCommandBufferStatusCompleted || cmd.error) {
        std::fprintf(stderr,"blur_copy_compute %s\n",cmd.error.description.UTF8String ?: "incomplete");
        return false;
    }
    uint64_t fence=0;
#ifndef XMETAL_APPLE_REFERENCE
    if (!(fence=cmd.submittedFence)) return false;
#endif
    [dst getBytes:result.data() bytesPerRow:pitch*4 fromRegion:region mipmapLevel:0];
    for (unsigned i=0;i<result.size();++i) {
        const uint32_t expected=taps ? (i%pitch<columns && i/pitch<rows ?
            input[i+(taps-1)*(offset ? pitch : 1)] : guard) :
            i%pitch>=x0 && i/pitch>=y0 ? input[i] : guard;
        if (result[i]!=expected) {
            std::fprintf(stderr,"blur_copy_compute pixel (%u,%u) got %08x expected %08x\n",
                         i%pitch,i/pitch,result[i],expected);
            return false;
        }
    }
    std::fill(result.begin(),result.end(),guard);
    [src getBytes:result.data() bytesPerRow:pitch*4 fromRegion:region mipmapLevel:0];
    if (result!=input) return false;
    const char *label=taps ? (offset ? "simd-y27" : "simd-x5") : (offset ? "offset" : "full");
    std::fprintf(csv,"qc-blur-%s,1,%u,%u,%u,%llu,%llu,%llu,0,PASS\n",
                 label,width,height,width*height,submit-start,done-submit,fence);
    return true;
}

bool filterMip(Device d, Library lib, bool agx, FILE *csv)
{
    auto name=agx ? @"variable_blur_downsample_compute_agx2" : @"variable_blur_downsample_compute";
    auto fn=[lib newFunctionWithName:name];
    if (!fn) return false;
    NSError *error=nil;
    auto pso=filterPipeline(d,(id)fn,16,&error);
    if (!pso || error || pso.maxTotalThreadsPerThreadgroup<512) {
        std::fprintf(stderr,"%s pipeline %s\n",name.UTF8String,error.description.UTF8String ?: "unavailable");
        return false;
    }
    auto td=[MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:256 height:128 mipmapped:YES];
    td.storageMode=MTLStorageModeShared;
    td.usage=MTLTextureUsageShaderRead|MTLTextureUsageShaderWrite;
    td.mipmapLevelCount=4;
    auto t=[d newTextureWithDescriptor:td];
    if (!t) return false;
    constexpr uint32_t values[]={0xff0000ff,0xff00ff00,0xff00ffff,0xffff0000};
    for (unsigned i=0;i<4;++i) {
        const auto w=256u>>i,h=128u>>i;
        std::vector<uint32_t> data(w*h,values[i]);
        [t replaceRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:i withBytes:data.data() bytesPerRow:w*4];
    }
    struct { uint16_t src,dst,width,height; float scaleX,scaleY; } args={1,2,64,32,1.f/64,1.f/32};
    auto cmd=[[d newCommandQueue] commandBuffer];
    auto enc=[cmd computeCommandEncoder];
    if (!enc) return false;
    [enc setComputePipelineState:pso];
    [enc setTexture:t atIndex:0];
    [enc setTexture:t atIndex:1];
    [enc setBytes:&args length:sizeof(args) atIndex:0];
    [enc setImageblockWidth:16 height:32];
    [enc dispatchThreadgroups:MTLSizeMake(4,1,1) threadsPerThreadgroup:MTLSizeMake(16,32,1)];
    [enc endEncoding];
    const auto start=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    [cmd commit];
    const auto submit=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    [cmd waitUntilCompleted];
    const auto done=clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW);
    if (cmd.status!=MTLCommandBufferStatusCompleted || cmd.error) {
        std::fprintf(stderr,"%s %s\n",name.UTF8String,cmd.error.description.UTF8String ?: "incomplete");
        return false;
    }
    uint64_t fence=0;
#ifndef XMETAL_APPLE_REFERENCE
    if (!(fence=cmd.submittedFence)) return false;
#endif
    unsigned pixels=0;
    for (unsigned i=0;i<4;++i) {
        const auto w=256u>>i,h=128u>>i,stride=w+16;
        std::vector<uint32_t> data(stride*h,0xdeadbeef);
        [t getBytes:data.data() bytesPerRow:stride*4 fromRegion:MTLRegionMake2D(0,0,w,h) mipmapLevel:i];
        for (unsigned j=0;j<data.size();++j) {
            const auto want=j%stride<w ? values[i==2?1:i] : 0xdeadbeefu;
            if (data[j]!=want) {
                std::fprintf(stderr,"%s level %u index %u got %08x expected %08x\n",name.UTF8String,i,j,data[j],want);
                return false;
            }
        }
        pixels+=w*h;
    }
    std::fprintf(csv,"qc-mip-%s,1,256,128,%u,%llu,%llu,%llu,0,PASS\n",agx?"agx2":"base",
                 pixels,submit-start,done-submit,fence);
    return true;
}
}
