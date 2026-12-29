/* SPDX-License-Identifier: BSD-2-Clause-Patent */
/* Work-interval time context, not a WI-to-fence identity. No thread, process,
 * surface or thread group identifiers cross the perfcontrol callback. */
#ifndef INFINITI_MINI_CLPC_TRACE_H
#define INFINITI_MINI_CLPC_TRACE_H
#include <stdint.h>
#include <stdbool.h>
#ifdef __cplusplus
extern "C" {
#endif

enum { ICW_SERVER=1, ICW_COMPOSITOR=2, ICW_CLIENT=3, ICW_LATENCY=4,
       ICW_CAP=1024, ICW_MISS=8, ICW_ACTIVE=1, ICW_HOLE=2, ICW_SHORT=4,
       ICW_LAT=8, ICW_WRAPPED=16, ICW_NO_SUBMIT=32 };
typedef struct { uint64_t start, finish, deadline, notify, meta; } IcWi;
typedef struct { uint64_t seq; IcWi data; } IcWiSlot;
typedef struct { uint64_t head; IcWiSlot slot[ICW_CAP]; } IcWiRing;
typedef struct { IcWi value; unsigned count, covers; } IcCandidate;
typedef struct { IcCandidate render, client; unsigned flags, normal, realtime; } IcPeak;

/* Each caller attempts a slot exactly once. An interrupted producer cannot
 * overwrite a newer generation. Readers use atomic payload words and verify
 * the generation again after copying. Skipped tickets remain visible. */
static inline void
icw_push(IcWiRing *r, const IcWi *v)
{
    const uint64_t ticket=__atomic_add_fetch(&r->head,1ULL,__ATOMIC_RELAXED);
    IcWiSlot *slot=&r->slot[(ticket-1)%ICW_CAP];
    uint64_t seq=__atomic_load_n(&slot->seq,__ATOMIC_RELAXED);
    if ((seq&1) || seq>=ticket*2 ||
        !__atomic_compare_exchange_n(&slot->seq,&seq,ticket*2-1,false,
                                     __ATOMIC_ACQ_REL,__ATOMIC_RELAXED)) return;
#define ICW_STORE(f) __atomic_store_n(&slot->data.f,v->f,__ATOMIC_RELAXED)
    ICW_STORE(start); ICW_STORE(finish); ICW_STORE(deadline); ICW_STORE(notify); ICW_STORE(meta);
#undef ICW_STORE
    __atomic_store_n(&slot->seq,ticket*2,__ATOMIC_RELEASE);
}
static inline bool
icw_read(const IcWiRing *r, uint64_t ticket, IcWi *v)
{
    if (!ticket) return false;
    const IcWiSlot *slot=&r->slot[(ticket-1)%ICW_CAP];
    if (__atomic_load_n(&slot->seq,__ATOMIC_ACQUIRE)!=ticket*2) return false;
#define ICW_READ(f) v->f=__atomic_load_n(&slot->data.f,__ATOMIC_RELAXED)
    ICW_READ(start); ICW_READ(finish); ICW_READ(deadline); ICW_READ(notify); ICW_READ(meta);
#undef ICW_READ
    __atomic_thread_fence(__ATOMIC_ACQUIRE);
    return __atomic_load_n(&slot->seq,__ATOMIC_RELAXED)==ticket*2;
}
static inline uint64_t
icw_meta(unsigned type, bool missed, char core, unsigned qos, unsigned urgency)
{
    /* XMWI1 stores counts in bits 12–33. The third urgency bit follows them. */
    return type | (missed ? (unsigned)ICW_MISS : 0u) |
        ((core=='P' ? 2u : core=='E' ? 1u : 0u)<<4) | ((qos&15u)<<6) |
        ((urgency&3u)<<10) | ((uint64_t)(urgency&4u)<<32);
}
/* All fields are absolute uptime microseconds. A unique covering candidate
 * is still only temporal evidence. Multiple candidates are counted and
 * intentionally leave the exported time tuple empty. */
static inline IcPeak
icw_peak(const IcWiRing *r, uint64_t previous, uint64_t submit, uint64_t latch)
{
    IcPeak p = {{{0,0,0,0,0},0,0},{{0,0,0,0,0},0,0},ICW_ACTIVE,0,0};
    if (!previous || previous>=latch) { p.flags|=ICW_SHORT; return p; }
    if (submit<previous || submit>latch) { p.flags|=ICW_NO_SUBMIT; submit=0; }
    const uint64_t hi=__atomic_load_n(&r->head,__ATOMIC_ACQUIRE);
    const uint64_t lo=hi>ICW_CAP ? hi-ICW_CAP : 0;
    if (lo) p.flags|=ICW_WRAPPED;
    uint64_t oldest=UINT64_MAX;
    for (uint64_t n=hi; n>lo; --n) {
        IcWi w;
        if (!icw_read(r,n,&w)) { p.flags|=ICW_HOLE; continue; }
        if (w.notify<oldest) oldest=w.notify;
        const unsigned type=(unsigned)w.meta&7;
        if (type==ICW_LATENCY) {
            /* A global scheduling sample reported in this interval. It is
             * neither the compositor's CPU time nor its individual latency. */
            if (w.notify>=previous && w.notify<=(submit ? submit : latch)) {
                p.flags|=ICW_LAT;
                if (w.start>p.normal) p.normal=(unsigned)w.start;
                if (w.finish>p.realtime) p.realtime=(unsigned)w.finish;
            }
            continue;
        }
        if (!w.start || w.finish<w.start || w.deadline<w.start ||
            w.finish>w.notify || w.start>=latch || w.finish<=previous) continue;
        IcCandidate *c=type==ICW_CLIENT ? &p.client : &p.render;
        ++c->count;
        if (submit && w.start<=submit && submit<=w.finish) {
            ++c->covers;
            c->value=w;
        } else if (c->count==1) c->value=w;
    }
    if (oldest>previous) p.flags|=ICW_SHORT;
    return p;
}
static inline bool
icw_unique(const IcPeak *p,const IcCandidate *c)
{
    return !(p->flags&(ICW_HOLE|ICW_SHORT)) && (c->covers==1 || c->count==1);
}
static inline uint64_t
icw_tag(const IcPeak *p,const IcCandidate *c)
{
    return (icw_unique(p,c) ? c->value.meta : 0ULL) |
        ((uint64_t)c->count<<12) | ((uint64_t)c->covers<<23);
}
void infiniti_clpc_trace_enable(void);
IcPeak infiniti_clpc_trace_peak(uint64_t previous,uint64_t submit,uint64_t latch);
#ifdef __cplusplus
}
#endif
#endif
