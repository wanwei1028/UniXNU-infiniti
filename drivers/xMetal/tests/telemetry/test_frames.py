# SPDX-License-Identifier: BSD-2-Clause-Patent
from read_frames import read_frames

job = "XMT1 J 0 4 0 21 4294967300 100 8000 27200 1600 31 0 2"
frame = "XMT1 D 0 443 4 21 21 0 23 4194 200 1200 0 1300 1500"
result = read_frames([frame, job])
row, = result["frames"]
assert row["queue"] == 4294967300 and row["cp_ns"] == 1000000 and row["submit_to_display_us"] == 1400
assert row["retire_us"] > row["latch_us"] and row["latch_source"] == "vsync"
prior = frame.replace("21 21 0 23 4194", "21 0 0 23 0").replace("1200 0", "1200 1250")
assert read_frames([job, prior])["frames"][0]["latch_source"] == "poll"
for flags in (2, 66):
    both = frame.replace("4194", str(flags)).replace("1200 0", "1200 1250")
    assert read_frames([job, both])["frames"][0]["global_ready_us"] == 1250
negative = 0
for orig, index, bad in [(job, 3, 5), (job, 4, 1), (job, 11, 1), (job, 12, 1), (job, 13, 64),
                         (job, 9, 8000), (job, 7, 400), (frame, 5, 0), (frame, 6, 19),
                         (frame, 7, 2), (frame, 9, 1024), (frame, 9, 512), (frame, 9, 1),
                         (frame, 9, 16), (frame, 13, 1100), (frame, 14, 0),
                         (frame, 6, 0), (frame, 9, 4192), (frame, 9, 4198),
                         (frame, 9, 4162), (frame, 9, 4130), (frame, 12, 1250)]:
    words = orig.split()
    words[index] = str(bad)
    lines = [(" ".join(words) if val == orig else val) for val in (job, frame)]
    assert len(read_frames(lines)["excluded"]) == 1, (orig, index)
    negative += 1
malformed = [[], [job, job], [frame, frame], [frame[:-5]], [job.replace("J 0", "J 2"), frame]]
for orig, fields in [(job, (3, 4, 5, 11, 12, 13)), (frame, range(4, 10))]:
    for index in fields:
        words = orig.split()
        words[index] = str(int(words[index]) + (1 << 32))
        malformed.append([" ".join(words) if val == orig else val for val in (job, frame)])
for lines in malformed:
    try:
        read_frames(lines)
    except ValueError:
        continue
    raise AssertionError(lines)
print(f"PASS XMT1 producer joins, late retirement, early completion and {negative+len(malformed)} negative cases")

if __name__ == "__main__":
    from test_timeline_worker import verify_worker
    verify_worker()
