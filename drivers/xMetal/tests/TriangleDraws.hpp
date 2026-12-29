// SPDX-License-Identifier: BSD-2-Clause-Patent
#pragma once
static unsigned triangleDraws(HostChannel &host,uint64_t va,unsigned words,unsigned vertices=3,unsigned level=0)
{
    CHECK(level<3 && words && words<=0xfffff);
    auto data=reinterpret_cast<const uint32_t *>(host.translate(va,4*words,1));
    unsigned count=0;
    CHECK(ib2_test::walk(data,words,[&](size_t,bool reg,unsigned op,const uint32_t *p,unsigned n) {
        if (!reg && op==0x3f) {
            CHECK(n==3);
            count+=triangleDraws(host,ib2_test::address(p),p[2],vertices,level+1);
        } else if (!reg && op==0x38) {
            CHECK(n==3 && p[1]==1 && p[2]==vertices);
            ++count;
        }
        return true;
    }));
    return count;
}
