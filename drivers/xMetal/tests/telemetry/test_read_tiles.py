# SPDX-License-Identifier: BSD-2-Clause-Patent
from read_tiles import decision

line = ("sample XMTILE1 size=1272x2772 format=115 draws=8 reads=0 load=2 grid=1x2 pixels=2100000 "
        "gmemBytes=18874368 q256=512 low=128 high=640 cut=384 sysTicks=0 gmemTicks=0 source=3 gmem=1 sample=1")
row = decision(line)
assert row["coverage"] == 2 and row["cutoff"] == 1.5 and row["mode"] == "GMEM"
assert row["sys_mean_ns"] is None
cold = line.replace("source=3", "source=0").replace("low=128 high=640 cut=384", "low=0 high=0 cut=0")
assert decision(cold)["cutoff"] is None
exact = line.replace("source=3", "source=2").replace("Ticks=0", "Ticks=19200")
assert decision(exact)["gmem_mean_ns"] == 1000000
for before, after in (("q256=512","q256=640"), ("512","385"), ("cut=384","cut=128"),
                      ("source=3","source=2"), ("gmem=1","gmem=0"), ("sample=1","")):
    try:
        decision(line.replace(before, after))
        raise AssertionError(before)
    except ValueError:
        pass
print("PASS coverage and CP tick conversion, cold start, malformed and unsupported interpolation rejection")
vsc = ("XMVSC1 grid=2x2 draws=8 low=2 high=10 cut=6 directTicks=19200 binnedTicks=9600 "
       "source=3 binned=1 sample=1")
row = decision(vsc)
assert row["threshold_unit"] == "draws" and row["cutoff"] == 6 and row["mode"] == "VSC"
assert row["binned_mean_ns"] == 500000 and row["direct_mean_ns"] == 1000000
try:
    decision(vsc.replace("2x2", "1x2"))
    raise AssertionError("accepted too few tiles")
except ValueError:
    pass
print("PASS VSC draw counts are independent of frame coverage")

cut = ("sample XMCUT1 vsc=0 size=3072x4096 stride=12288 format=70 group=4 reads=0 load=1 "
       "grid=2x2 pixels=4194304 gmemBytes=18874368 pitch=0/0 low=128 high=640 cut=384 "
       "ticks=1000/1500/3000/2500 age=7")
row = decision(cut)
assert row["source"]=="retired" and row["low_ticks"]=={"sys":1000, "gmem":1500}
assert row["draws"]==4 and row["cutoff"]==1.5 and row["guard"]==52/256
vc = (cut.replace("vsc=0","vsc=1").replace("group=4","group=128").replace("pitch=0/0","pitch=4160/16448")
      .replace("128 high=640 cut=384","2 high=10 cut=6").replace("1500/3000/2500","2000/3000/2000"))
row = decision(vc)
assert row["cutoff"]==6 and row["coverage_per_draw"]==0.5 and row["guard"]==1
assert row["high_mean_ns"]=={"direct":156250,"binned":104167}
assert decision(vc.replace("group=128","group=0"))["coverage_per_draw"] is None
assert decision(cut.replace("1000/1500","1000/2500").replace("cut=384","cut=512"))["cutoff"]==2
for src,before,after in ((cut,"age=7","age=2049"), (cut,"age=7",""), (cut,"cut=384","cut=383"),
                         (cut,"group=4","group=0"), (vc,"grid=2x2","grid=2x1"), (vc,"4160/","0/"),
                         (vc,"age=7","age=4294967296"), (cut,"1000/","0/"), (cut,"2500 age","1920001 age"),
                         (cut,"1000/","1350/"), (vc,"3000/","1500/"), (vc,"ticks=","ticks=1/")):
    try:
        decision(src.replace(before,after))
        raise AssertionError(before)
    except ValueError:
        pass
print("PASS independently reconstructed two retired cutoffs, unequal slopes, cold and malformed evidence")

from read_tiles import messages
import json
probe = ("XMRET1 vsc=0 size=1272x2772 format=115 grid=1x2 draws=4 q256=512 "
         "mode=1 ticks=19200 means=9600/19200 valid=3/1")
sample = decision(probe)
assert sample["elapsed_ns"]==1000000 and sample["coverage"]==2
assert sample["mode"]=="GMEM" and sample["source"]=="measurement" and "cutoff" not in sample
probe_v = probe.replace("vsc=0","vsc=1").replace("grid=1x2","grid=2x2")
assert decision(probe_v)["coverage_per_draw"]==2 and decision(probe_v)["mode"]=="VSC"
for field in ("eventMessage","msg"):
    assert messages(json.dumps({field:probe+"\n"+cut}))==[probe,cut]
for before,after in (("vsc=0","vsc=1"), ("valid=3/1","valid=3/0"), ("valid=3/1","valid=4/1"),
                     ("valid=3/1","valid=0/1"), ("19200 means","0 means"), ("19200 means","19201 means"),
                     ("q256=512","q256=16385"), ("grid=1x2","grid=0x2"), ("19200 means","1920001 means")):
    try:
        decision(probe.replace(before,after))
        raise AssertionError(before)
    except ValueError:
        pass
print("PASS independently retired intervals and both JSON log formats, no inference of missing cutoffs")

snapshot = "XMGATE1 groups=8 counts=" + "0/" * 12 + "3/0/0/0/2/1/2"
g = decision(snapshot)
assert g["groups"] == 8 and g["counts"]["exact_height"] == 3 and g["counts"]["eligible"] == 2
assert g["counts"]["no_coverage"] == 1 and g["source"] == "eligibility"
for bad in (snapshot[:-1], snapshot+"1", snapshot+"/0", snapshot.replace("=8", "=9"),
            snapshot.replace("=8", "=0"), snapshot.replace("=8", "=18446744073709551616")):
    try:
        decision(bad)
    except ValueError:
        continue
    raise AssertionError("accepted invalid gate snapshot")
print("PASS tile eligibility snapshots, disjoint counts and six malformed reports")
