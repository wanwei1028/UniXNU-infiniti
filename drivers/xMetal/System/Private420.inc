// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "xMetalPrivate420Lib.inc"

static air::TextureFormat generalStorageFormat(xMetalTexture *tex)
{
    if (tex.pixelFormat!=video420::combinedFormat) return storageFormat(tex.pixelFormat);
    return tex.storageMode==MTLStorageModePrivate && tex.privateLuma && tex.privateChroma
        ? air::TextureFormat::Private420Working : air::TextureFormat::Invalid;
}

@interface xMetal420Programs : NSObject {
@public
    LiveProgram encode, decode;
}
@end
@implementation xMetal420Programs
@end

static IOReturn resolvePrivate420(Session::Batch &batch,xMetalTexture *image)
{
    static char key;
    auto *device=image.device;
    xMetal420Programs *programs=objc_getAssociatedObject(device,&key);
    if (!programs) @synchronized (device) {
        programs=objc_getAssociatedObject(device,&key);
        if (!programs) {
            programs=[xMetal420Programs new];
            if (!programs) return kIOReturnNoMemory;
            try {
                std::string error;
                auto lib=air::Library::open(kXMetalPrivate420Metallib,sizeof(kXMetalPrivate420Metallib),error);
                if (!lib) return kIOReturnUnsupported;
                for (bool encode : {true,false}) {
                    std::array<air::TextureFormat,128> formats{};
                    if (encode) formats[1]=air::TextureFormat::R8Unorm;
                    formats[2]=encode ? air::TextureFormat::RG8Unorm : air::TextureFormat::RGBA16Float;
                    auto set=std::make_shared<ProgramSet>();
                    set->primary=lib->compileGeneralCompute(device.chipID,encode ? "encode420":"decode420",{},
                                                           {8,8,1},64,formats,{},false,error);
                    if (!set->primary || !NativeCompute::supportsGeneral(*set->primary)) return kIOReturnUnsupported;
                    if (auto rc=set->prepare(device.session)) return rc;
                    (encode ? programs->encode : programs->decode)=std::move(set);
                }
            } catch (const std::bad_alloc &) { return kIOReturnNoMemory; }
            objc_setAssociatedObject(device,&key,programs,OBJC_ASSOCIATION_RETAIN);
        }
    }
    for (bool encode : {true,false}) {
        auto &program=encode ? programs->encode : programs->decode;
        const auto &layout=program->primary->generalCompute();
        xMetalTexture *textures[]={encode ? image : image.privateLuma,
                                  encode ? image.privateLuma : image.privateChroma,
                                  encode ? image.privateChroma : image};
        NativeCompute::GeneralSampleView samples[2]{};
        NativeCompute::GeneralStorageView stores[2]{};
        NativeCompute::GeneralDispatch d{};
        d.samples=samples;
        d.storages=stores;
        for (const auto &slot:layout.samples) {
            if (slot.index>=3 || d.sampleCount>=2) return kIOReturnBadArgument;
            auto *t=textures[slot.index];
            auto &v=samples[d.sampleCount++];
            v={t.backing,sampledFormat(t.pixelFormat),slot.index,3,uint32_t(t.width),uint32_t(t.height),
               1,1,0,t.bytesPerRow,true,false,{},xmetal::a8xx::identitySwizzle};
            v.chain.uncompressedPrivate=!t.allowGPUOptimizedContents;
        }
        for (const auto &slot:layout.storages) {
            if (slot.index>=3 || d.storageCount>=2) return kIOReturnBadArgument;
            auto *t=textures[slot.index];
            auto &v=stores[d.storageCount++];
            v={t.backing,sampledFormat(t.pixelFormat),slot.index,3,uint32_t(t.width),uint32_t(t.height),0,t.bytesPerRow,true};
            v.chain.uncompressedPrivate=!t.allowGPUOptimizedContents;
        }
        d.threads[0]=d.threads[1]=8;
        d.groups[0]=(uint32_t(textures[2].width)+7)/8;
        d.groups[1]=(uint32_t(textures[2].height)+7)/8;
        d.groups[2]=d.threads[2]=1;
        batch.encoderBoundary();
        if (auto rc=NativeCompute::appendGeneral(batch,program,d)) return rc;
    }
    batch.encoderBoundary();
    return kIOReturnSuccess;
}
