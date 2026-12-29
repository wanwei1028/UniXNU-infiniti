// SPDX-License-Identifier: BSD-2-Clause-Patent
#include "InfinitiPdpStatus.h"
#include <cassert>
#include <cstdio>
using namespace infiniti_pdp;
int main() {
    assert(mapped(base,bytes,4096));
    assert(!mapped(base+4,bytes,4096));
    assert(!mapped(base,bytes-4,4096));
    assert(!mapped(base,4096,4096));
    assert(!mapped(base,bytes,0));
    assert(!mapped(base,bytes,1));
    assert(!mapped(base,bytes,UINTPTR_MAX-3));
    unsigned count=0;
    for(unsigned a=0;a<64;++a) for(unsigned b=0;b<64;++b) {
        static constexpr unsigned expected[]={4,260,16,272};
        auto read=[](unsigned pattern) {
            unsigned n=0;
            Sample s=sample([&](unsigned offset) {
                assert(n<4 && offset==expected[n]);
                const auto pos=n++;
                return (pattern>>(pos<2?2*pos:pos+2)) & (pos<2?3u:1u);
            });
            assert(n==4);
            return s;
        };
        Sample left=read(a),right=read(b);
        const bool sameTx = left.txStatus==right.txStatus && left.txFlags==right.txFlags;
        assert(txValid(left) && txValid(right));
        assert(rxValid(left) && rxValid(right));
        assert(txFree(left) == (left.txStatus==1u));
        assert(compare(left,right)==(sameTx?State::Stable:State::Changed));
        for(unsigned bit=1;bit<32;++bit) {
            Sample x=left;
            x.txFlags|=1u<<bit;
            assert(!txValid(x) && !txFree(x) && compare(left,x)==State::Reserved);
            // P2A RX vendor bits (e.g. PLK110 boot114 rx_flags=0x10000) are recorded
            // for diagnostics without poisoning A2P TX usability or state comparison.
            x=left;x.rxFlags|=1u<<bit;
            assert(!rxValid(x) && txValid(x) && x.rxFlags==(left.rxFlags|(1u<<bit)));
            assert(compare(x,left)==State::Stable);
            if(bit>=2) {
                x=left;x.txStatus|=1u<<bit;
                assert(!txValid(x) && !txFree(x) && compare(left,x)==State::Reserved);
                x=left;x.rxStatus|=1u<<bit;
                assert(!rxValid(x) && txValid(x) && compare(x,left)==State::Stable);
            }
        }
        ++count;
    }
    // Exact PLK110 boot114 hardware sample: rx_st=0x1 tx_st=0x1 rx_flags=0x10000 tx_flags=0.
    const Sample boot114{1u, 1u, 0x10000u, 0u};
    assert(txValid(boot114) && txFree(boot114) && !rxValid(boot114));
    assert(compare(boot114, boot114) == State::Stable);
    std::printf("PASS %u PDP endpoint pairs, TX-only reserved checks, PLK110 rx_flags=0x10000 and map restrictions\n",count);
}
