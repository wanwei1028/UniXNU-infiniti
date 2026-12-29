// SPDX-License-Identifier: BSD-2-Clause-Patent
// macOS-only peer. It checks a real A840 draw packet and replays only
// explicit CP_MEMCPY. It never evaluates a shader or produces a display.
#include "HostChannel.hpp"
#include "../NativeAdrenoFlexABI.hpp"
#include "A840Context.hpp"
#include "../NativeDraw.hpp"
#include "../OwnedSurface.hpp"
#include "xMetalAir.hpp"
#include <CommonCrypto/CommonDigest.h>
#include <fstream>
#include <string>

using namespace xmetal::driver;
using namespace xmetal::driver::test;
using namespace xmetal::air;
namespace {
using Frame = OwnedSurface;
constexpr uint64_t imported = UINT64_C(0x1000000fe);
struct Peer final : Channel {
    HostChannel host;
    const std::string mode;
    uint64_t base = 0, gpu = 0;
    bool pinned = false, freed = false, copied = false;
    unsigned imports = 0, maps = 0;
    explicit Peer(Events &e, const std::string &what) : host(e), mode(what)
    {
        host.allowBatch = mode == "mixed" || mode == "draw-then-blit";
        host.device.va_size = 64u << 20;
        host.params.max_bo_bytes = 16u << 20;
        host.params.flags |= NativeAdrenoParamsImportRwCoherent;
        if (mode == "unsupported") host.params.flags &= ~NativeAdrenoParamsImportRwCoherent;
        if (mode == "no-import") host.params.flags &= ~NativeAdrenoParamsHostImport;
    }
    IOReturn map(uint32_t t, void **a, uint64_t *n) override { return host.map(t,a,n); }
    IOReturn unmap(uint32_t t, void *a) override { return host.unmap(t,a); }
    IOReturn close() override { return host.close(); }
    IOReturn call(uint32_t method, const void *in, size_t n, void *out, size_t bytes) override
    {
        auto read = [&](auto &v) { CHECK(in && n==sizeof(v)); std::memcpy(&v,in,n); };
        auto send = [&](auto v) { CHECK(out && bytes==sizeof(v)); std::memcpy(out,&v,bytes); };
        if (method==NativeAdrenoMethodBoImport) {
            NativeAdrenoAbiBoImport v{}; read(v);
            CHECK(!pinned && !base && v.address && !(v.address&4095) && v.bytes==Frame::allocationBytes);
            ++imports;
            if (mode=="reject") return kIOReturnNotPermitted;
            base=v.address;
            pinned=true;
            send(NativeAdrenoAbiBoAllocReply{mode=="duplicate" ? 1u : mode=="zero" ? 0u : imported});
            return kIOReturnSuccess;
        }
        if (method==NativeAdrenoMethodBoMap) {
            NativeAdrenoAbiBoMap v{}; read(v);
            if (v.handle==imported) {
                ++maps;
                CHECK(pinned && !gpu && v.permissions==3 && v.writeback==1 && v.shareability==3 &&
                      v.reserved==xmetal::driver::abi::MapRequireWritableCoherentImport);
                CHECK(v.iova>=host.device.va_start && !(v.iova&4095) &&
                      v.iova+Frame::allocationBytes<=host.device.va_start+host.device.va_size);
                for (const auto &item : host.bos) {
                    const auto &b=item.second;
                    CHECK(b.va+b.bytes<=v.iova || v.iova+Frame::allocationBytes<=b.va);
                }
                if (mode=="old-driver") return kIOReturnBadArgument;
                gpu=v.iova;
                send(NativeAdrenoAbiBoMapReply{gpu+(mode=="wrong-va"?4096:0)});
                return kIOReturnSuccess;
            }
        }
        if (method==NativeAdrenoMethodBoFree) {
            NativeAdrenoAbiBoFree v{}; read(v);
            if (v.handle==imported) {
                CHECK(pinned && !freed && !host.busy && !bytes);
                if (mode=="free") return kIOReturnIOError;
                pinned=false;
                freed=true;
                return kIOReturnSuccess;
            }
        }
        if (method==NativeAdrenoMethodSubmit && gpu) {
            CHECK(pinned && !freed);
            if (mode=="submit") return kIOReturnIOError;
            if (mode=="zero-fence") host.zeroFence=true;
            const auto status=host.call(method,in,n,out,bytes);
            if (mode=="same-fence") send(NativeAdrenoAbiSubmitReply{1});
            return status;
        }
        if (method!=NativeAdrenoMethodWaitFence) return host.call(method,in,n,out,bytes);
        NativeAdrenoAbiWaitFence v{}; read(v);
        CHECK(host.busy && v.timeout_ns==1000000000ULL && v.fence && !bytes);
        ++host.events.waits;
        const auto &ib=host.ib;
        if (host.batch.buffer_count==2) {
            CHECK(!pinned && host.allowBatch);
            const bool lastDraw=mode=="mixed";
            const auto &draw=host.batch.buffers[lastDraw?1:0];
            const auto &copy=host.batch.buffers[lastDraw?0:1];
            CHECK(draw.bytes==(sm8850gpu::context::prefixWords+455)*4 && copy.bytes==28);
            host.replay(copy);
            host.busy=false;
            return kIOReturnSuccess;
        }
        if (ib.bytes==(sm8850gpu::context::prefixWords+455)*4) {
            CHECK(!pinned);
            host.busy=false;
            return kIOReturnSuccess;
        }
        if (!gpu) {
            host.replay();
            host.busy=false;
            return kIOReturnSuccess;
        }
        CHECK(pinned && !freed && ib.bytes==155232 && host.events.submissions==2);
        if (mode=="timeout") return kIOReturnTimeout;
        if (mode=="fault") ++host.faults;
        if (mode=="suspend") ++host.suspends;
        const auto *p=reinterpret_cast<const uint32_t *>(host.translate(ib.iova,ib.bytes,1));
        auto *destination=reinterpret_cast<uint8_t *>(base);
        // In the test peer the host plays the CP. Never do this in the client.
        auto &src=host.bo(1);
        for (unsigned y=0;y<Frame::height;++y) {
            for (unsigned j=0; j<2; ++j,p+=7) {
                const size_t delta=Frame::pitch*y+j*4096;
                CHECK(p[0]==0x70758005 && p[1]==(j?248u:1024u) && p[6]==0x70928000);
                CHECK((p[2]|uint64_t(p[3])<<32)==src.va+delta);
                CHECK((p[4]|uint64_t(p[5])<<32)==gpu+delta);
                std::memcpy(destination+delta,static_cast<uint8_t *>(src.data)+delta,4*p[1]);
            }
        }
        copied=true;
        host.busy=false;
        return kIOReturnSuccess;
    }
};

void run(const std::string &mode, const Shader &vs, const Shader &fs)
{
    Events events{};
    auto ch = std::make_unique<Peer>(events,mode);
    Peer &peer = *ch;
    std::shared_ptr<Session> s;
    CHECK(!Session::open(std::move(ch),s));
    std::unique_ptr<Buffer> target, vertices;
    CHECK(!s->newBuffer(Frame::allocationBytes,target) && !s->newBuffer(96,vertices));
    auto *p=static_cast<uint8_t *>(target->contents());
    CC_SHA256_CTX hash{};
    Frame::Digest expected{};
    CHECK(CC_SHA256_Init(&hash));
    for (unsigned y=0;y<Frame::height;++y) {
        for (unsigned x=0;x<Frame::pitch;++x) p[x]=uint8_t((x*71+y*109)^(x>>8)^(y>>8));
        CHECK(CC_SHA256_Update(&hash,p,Frame::pixelRowBytes));
        p+=Frame::pitch;
    }
    CHECK(CC_SHA256_Final(expected.data(),&hash));
    NativeDraw::Pass call{vertices.get(),0,0,*target,Frame::width,Frame::height,Frame::pitch,
                          mode=="rgba" ? NativeDraw::Color::RGBA8Unorm : NativeDraw::Color::BGRA8Unorm};
    if (mode=="crop") --call.width;
    auto draw = [&] {
        Completion c;
        if (peer.host.allowBatch) {
            std::unique_ptr<Buffer> scratch;
            CHECK(!s->newBuffer(4,scratch));
            const Copy copy{vertices.get(),0,scratch.get(),0,4};
            if (mode=="mixed") {
                // The final planner can reject a layout after earlier private
                // IBs have been staged. Nothing may reach the transport.
                const auto before = s->allocatedSize();
                auto bad = call;
                bad.pitch = 1;
                Session::Batch invalid(*s, Session::Programs::OneShot);
                CHECK(!invalid.blit(&copy,1));
                CHECK(!NativeDraw::append(invalid,vs,fs,bad));
                CHECK(invalid.execute(1000000000ULL,c)==kIOReturnBadArgument);
                CHECK(!c.fence && !c.retired && !events.submissions && s->allocatedSize()==before);
            }
            Session::Batch batch(*s, Session::Programs::OneShot);
            if (mode=="mixed") CHECK(!batch.blit(&copy,1));
            CHECK(!NativeDraw::append(batch,vs,fs,call));
            if (mode=="draw-then-blit") CHECK(!batch.blit(&copy,1));
            CHECK(!batch.execute(1000000000ULL,c));
        } else CHECK(!NativeDraw::execute(*s,vs,fs,call,1000000000ULL,c));
        CHECK(c.retired && c.fence==events.submissions && c.fence>0);
        return c.fence;
    };
    std::unique_ptr<Frame> output;
    Completion c;
    CHECK(Session::copyRetiredDraw(*target,1,output,c)==kIOReturnBadArgument);
    const uint64_t first=draw();
    CHECK(Session::copyRetiredDraw(*vertices,first,output,c)==kIOReturnBadArgument);
    CHECK(Session::copyRetiredDraw(*target,first+1,output,c)==kIOReturnBadArgument);
    CHECK(Session::copyRetiredDraw(*target,0,output,c)==kIOReturnBadArgument);
    if (mode=="superseded") CHECK(draw()!=first);
    if (mode=="overwritten") {
        const Copy copy{vertices.get(),0,target.get(),0,4};
        CHECK(!s->execute(&copy,1,1000000000ULL,c) && c.retired);
    }
    if (mode=="status") ++peer.host.faults;
    if (mode=="no-command") peer.host.failMap=true;
    const auto before=s->allocatedSize();
    const auto status=Session::copyRetiredDraw(*target,first,output,c);
    if (mode=="normal" || mode=="mixed") {
        CHECK(!status && c.retired && c.fence==2 && peer.freed && !peer.pinned && peer.copied);
        CHECK(output && !output->base() && output->verifyLayout() && s->allocatedSize()==before);
        Frame::Digest digest{};
        CHECK(output->readbackPixelSHA256(digest) && digest==expected);
        CHECK(output->readbackSHA256(digest) && digest!=expected);
        output.reset();
        CHECK(Session::copyRetiredDraw(*target,first,output,c)==kIOReturnBadArgument);
        CHECK(!output && events.submissions==2 && events.waits==2 && peer.maps==1);
    } else {
        CHECK(status && !output);
        if (mode=="blocked") CHECK(status==kIOReturnBusy && !peer.imports);
        else if (mode=="rgba" || mode=="crop" || mode=="superseded" || mode=="overwritten" || mode=="draw-then-blit")
            CHECK(status==kIOReturnBadArgument && !peer.imports);
        else if (mode=="unsupported" || mode=="no-import") CHECK(status==kIOReturnUnsupported && !peer.imports);
        else if (mode=="status" || mode=="no-command") CHECK(!peer.imports && events.submissions==1);
        else if (mode=="reject") CHECK(peer.imports==1 && !peer.maps && s->allocatedSize()==before);
        else if (mode=="wrong-va" || mode=="old-driver")
            CHECK(peer.freed && !peer.copied && events.submissions==1 && s->allocatedSize()==before);
        else {
            CHECK(peer.pinned && !peer.freed);
            std::unique_ptr<Buffer> again;
            CHECK(s->newBuffer(4,again) && !again);
        }
    }
    vertices.reset();
    target.reset();
    const auto result=s->close();
    CHECK(!s->allocatedSize() && events.closes==1);
    if (mode=="normal" || mode=="mixed" || mode=="draw-then-blit") CHECK(!result && !events.abandoned && events.allocations==events.frees);
}
} // namespace

int main(int argc, char **argv)
{
    if (argc!=3) return 2;
    std::ifstream file(argv[1],std::ios::binary);
    std::vector<uint8_t> bytes((std::istreambuf_iterator<char>(file)),{});
    std::string why;
    auto lib=Library::open(bytes.data(),bytes.size(),why);
    CHECK(lib);
    auto vs=lib->compile(XMETAL_A840_CHIP_ID,"passVertex",Stage::Vertex,0,why);
    auto fs=lib->compile(XMETAL_A840_CHIP_ID,"shadeTint",Stage::Fragment,0,why);
    CHECK(vs && fs);
    const std::string mode=argv[2];
    if (mode=="normal") {
        for (const char *test : {"rgba","crop","superseded","overwritten","unsupported","no-import",
                                  "no-command","reject","wrong-va","old-driver","status","normal","draw-then-blit","mixed","normal"})
            run(test,*vs,*fs);
    } else {
        run(mode,*vs,*fs);
        run("blocked",*vs,*fs);
    }
    std::printf("PASS private IOSurface transport %s. Host CP peer only.\n",argv[2]);
}
