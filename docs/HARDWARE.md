# OnePlus 15 PLK110 porting evidence

The OnePlus 15 PLK110 (Infiniti, SM8850, Adreno 840 v2) has booted iOS 27.0.1 (24A446, arm64e) to SpringBoard through Canoe. Boot208 is the latest running baseline in these records. Boot209 passed host checks and was installed, with all seven boot files matching readback after unmount and a successful filesystem check. The handset was still running Android at that checkpoint, with the owner deferring the reboot. Boot208 was retained as the rollback build. The first boot209 iOS session and its runtime acceptance are pending.

## Scope of this record

These observations are from the developer's integrated PLK110 builds. They describe earlier hardware experiments. The public source preview has separate [host checks](../README.md#source-checks) and does not reproduce the device image. Firmware, private device data, extracted libraries and deployment history stay local.

## Observed on PLK110

- The direct Canoe firmware path provided a framebuffer, wrote diagnostics to FAT, reached the kernel, and returned to Android after testing. An eight-core diagnostic observed all cores online, passed EL1 pointer authentication and exchanged interprocessor interrupts in both directions with all seven secondary cores. It also exercised two high-memory probes in an 8 GiB allocation. The nested UniXNU menu path and DMA coverage still need verification.
- Boot206 recovered GPU initialization after the boot205 startup abort. In one 10.09-second Settings scroll, the panel interrupt rate was 120.45 Hz. The driver recorded 74.45 software latches per second, and the sampled region changed 66.82 times per second. Continuous delivery of 120 distinct frames per second remains open.
- Boot206 recorded one raise-to-wake event and ambient light readings of 2–65 lux in CoreBrightness. The owner saw no brightness change during the cover-and-uncover test. The relationship between the ambient light reading, the system request, the panel write, and visible luminance still needs measurement.
- Boot208 Safari AVC and Douyin HEVC sessions reported 7,054 and 689 decoded frames, respectively, with zero reported decoder drops. The system video capture recorded 7,793 QuartzCore texture allocation failures, including 190 in a five-second app-switching interval. Visible playback continuity remains open. Boot206's Geekbench 7 GPU run aborted during MPS function stitching. A completed GPU score is still pending.

## Boot209 host checks

The full host regression for iOS 24A446 checked 995 inputs and covered video surface reuse, staged publication, and render and compute cases. The shader-library scan compared both versions against the same input set.

| Shader audit scope | Boot208 | Boot209 |
| --- | ---: | ---: |
| Entries without function constants, including low-level emission | 18,344 / 24,936 | 19,816 / 24,936 (79.47%) |
| Templates at sampled settings, including low-level emission | 3,299 / 5,570 | 3,395 / 5,570 (60.95%) |

The scan found no previously emitting entries lost in that set. The boot209 totals include 292 entries without function constants and 218 template entries that emitted only in low-level checks. The audit sampled template settings and tracked shader emission separately from pipeline creation and correct rendering on Adreno hardware. Targeted MPS and video cases passed on the host. Visible video playback, a completed Geekbench 7 GPU score, frame pacing, and automatic brightness are pending for boot209.
