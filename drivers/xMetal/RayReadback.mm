// SPDX-License-Identifier: BSD-2-Clause-Patent
#import <Metal/Metal.h>
#ifndef XMETAL_APPLE_REFERENCE
#import "xMetal.h"
#endif
#include <cstdio>
#include <cstring>

static bool finish(id<MTLCommandBuffer> cmd,const char *stage)
{
    [cmd commit];
    [cmd waitUntilCompleted];
    if (cmd.status!=MTLCommandBufferStatusCompleted) {
        std::fprintf(stderr,"%s failed: %s\n",stage,cmd.error.description.UTF8String?:"invalid command buffer");
        return false;
    }
#ifndef XMETAL_APPLE_REFERENCE
    const auto fence=[(xMetalCommandBuffer *)(id)cmd submittedFence];
    std::printf("%s fence=%llu\n",stage,fence);
    if (!fence) return false;
#endif
    return true;
}

int main(int argc,char **argv)
{
    if (argc!=3 || std::strcmp(argv[1],"--verify-ray")) return 2;
    @autoreleasepool {
        NSError *error=nil;
#ifdef XMETAL_APPLE_REFERENCE
        auto d=MTLCreateSystemDefaultDevice();
        if (!d.supportsRaytracing) return 3;
#else
        auto native=[xMetalDevice openWithError:&error];
        if (!native || native.chipID!=0x44050a31 || !native.registryID) {
            std::fprintf(stderr,"A840 unavailable: %s\n",error.description.UTF8String?:"device mismatch");
            return 3;
        }
        id<MTLDevice> d=(id)native;
#endif
        std::printf("%s registryID=%#llx\n",d.name.UTF8String,d.registryID);
        auto url=[NSURL fileURLWithPath:[NSString stringWithUTF8String:argv[2]]];
        auto lib=[d newLibraryWithURL:url error:&error];
        auto q=[d newCommandQueue];
        if (!lib || !q) {
            std::fprintf(stderr,"Ray library or queue: %s\n",error.description.UTF8String?:"missing resource");
            return 4;
        }
        auto build=[&](MTLAccelerationStructureDescriptor *desc,const char *name)->id<MTLAccelerationStructure> {
            auto p=[d accelerationStructureSizesWithDescriptor:desc];
            auto a=[d newAccelerationStructureWithDescriptor:desc];
            auto scratch=[d newBufferWithLength:p.buildScratchBufferSize options:MTLResourceStorageModePrivate];
            if (!a || !scratch) return nil;
            auto cmd=[q commandBuffer];
            auto e=[cmd accelerationStructureCommandEncoder];
            if (!e) return nil;
            [e buildAccelerationStructure:a descriptor:desc scratchBuffer:scratch scratchBufferOffset:0];
            [e endEncoding];
            return finish(cmd,name)?a:nil;
        };
        float pts[][3]={{0,0,0},{1,0,0},{0,1,0},{3,0,0},{4,0,0},{3,1,0}};
        auto tri=[MTLAccelerationStructureTriangleGeometryDescriptor descriptor];
        tri.vertexBuffer=[d newBufferWithBytes:pts length:sizeof(pts) options:0];
        tri.vertexStride=12;
        tri.triangleCount=2;
        tri.opaque=YES;
        auto bottom=[MTLPrimitiveAccelerationStructureDescriptor descriptor];
        bottom.geometryDescriptors=@[tri];
        auto blas=build(bottom,"BLAS");
        if (!blas) return 5;
        MTLAccelerationStructureUserIDInstanceDescriptor records[3]{};
        for (unsigned i=0;i<3;++i) {
            float mat[]={1,0,0,0,1,0,0,0,1,i==2?5.25f:6.f*i,0,0};
            std::memcpy(&records[i].transformationMatrix,mat,sizeof(mat));
            records[i].userID=100*(i+1);
            records[i].mask=i==2?32:15;
        }
        auto top=[MTLInstanceAccelerationStructureDescriptor descriptor];
        top.instanceDescriptorBuffer=[d newBufferWithBytes:records length:sizeof(records) options:0];
        top.instanceDescriptorType=MTLAccelerationStructureInstanceDescriptorTypeUserID;
        top.instanceDescriptorStride=sizeof(records[0]);
        top.instanceCount=3;
        top.instancedAccelerationStructures=@[blas];
        auto tlas=build(top,"TLAS");
        if (!tlas) return 6;
        float x[64];
        constexpr float origins[]={.25f,6.25f,3.25f,5.5f};
        constexpr uint32_t expected[][4]={{1,0,2,0},{100,201,100,0}};
        for (unsigned i=0;i<64;++i) x[i]=origins[i%4];
        auto input=[d newBufferWithBytes:x length:sizeof(x) options:0];
        auto output=[d newBufferWithLength:sizeof(x)+16 options:0];
        if (!input || !output) return 7;
        for (unsigned k=0;k<2;++k) {
            NSString *name=k?@"instanced":@"closest";
            auto fn=[lib newFunctionWithName:name];
            auto pso=fn?[d newComputePipelineStateWithFunction:fn error:&error]:nil;
            if (!pso) {
                std::fprintf(stderr,"%s: %s\n",name.UTF8String,error.description.UTF8String?:"PSO unavailable");
                return 8;
            }
            std::memset(output.contents,0xcd,output.length);
            auto cmd=[q commandBuffer];
            auto enc=[cmd computeCommandEncoder];
            [enc setComputePipelineState:pso];
            if (k) [enc useResource:blas usage:MTLResourceUsageRead];
            [enc setAccelerationStructure:k?tlas:blas atBufferIndex:6*k];
            [enc setBuffer:input offset:0 atIndex:6*k+1];
            [enc setBuffer:output offset:0 atIndex:6*k+2];
            [enc dispatchThreadgroups:MTLSizeMake(1,1,1) threadsPerThreadgroup:MTLSizeMake(64,1,1)];
            [enc endEncoding];
            if (!finish(cmd,name.UTF8String)) return 9;
            const auto *values=static_cast<const uint32_t *>(output.contents);
            for (unsigned i=0;i<68;++i) {
                const uint32_t want=i<64?expected[k][i%4]:0xcdcdcdcd;
                if (values[i]!=want) {
                    std::fprintf(stderr,"%s [%u] expected=%u actual=%u\n",name.UTF8String,i,want,values[i]);
                    return 10;
                }
            }
            std::printf("%s PASS 64 rays + guard 16B\n",name.UTF8String);
        }
    }
}
