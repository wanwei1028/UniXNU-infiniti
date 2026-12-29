# Native A840 compute submission contract

Build the SoC xMetal compiler and run its compute verifier first.
From the device repository run the following command with a fresh directory.

```sh
python3 -B drivers/xMetal/tests/verify-compute-submit.py \
  --build "$NATIVE_BUILD" --out "$FRESH_DIR"
```

NativeCompute::supports and execute both validate the trusted compiler's
reflection and actual code. The command queue must keep the compiler output
and both buffers alive until execute returns, including the synchronous wait.
Only complete 64-thread groups along x are supported. Use separate buffers
and offsets aligned to each verified element width. Scalar uint programs
use four bytes per invocation. Float4 programs use sixteen. Public buffers are read/write GPU mappings.
The code, descriptor and IB allocations are private GPU-read-only mappings.

The common Session path checks fault counters before submission and after a
successful wait. Only a nonzero driver fence triggers the acceptance
notification. An uncertain submission or failed wait poisons the session
and retains all mappings for driver teardown. A cleanup error after a
confirmed wait still returns an error and leaves retired set. Callers must
check the IOReturn before reporting completion.

The macOS tests inspect staging memory before and after the acceptance
notice, leave both public buffers untouched, and exercise completion,
rollback, fault, suspend and timeout handling with a host transport.
They also run the existing Session blit tests. TSan instruments the Session,
transport and tests. ASan/UBSan additionally rebuilds xMetal C++.
The arm64e iOS 27 link check uses the production compiler and IOKit path.
No device is opened. A real xMetal readback needs source and destination
guard regions, a confirmed driver fence, unchanged fault and suspend
counters and a comparison of all GPU-written elements against the source.
