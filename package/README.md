# Infiniti board hardware

These sources describe the OnePlus 15 PLK110 board. The SM8850 transport and register definitions are in the companion `UniXNU-sm8850-common` checkout. The board files add panel and touchscreen wiring, scanout and brightness policies, CPU and GPU controls, sensor sample handling, and peripheral power policies. `board-support/` holds board-specific inputs used with the common transport code.

## Host checks

Run with Clang, AddressSanitizer, UndefinedBehaviorSanitizer, and Python 3 installed.

```sh
bash scripts/hardware/check.sh ../UniXNU-sm8850-common
```

The argument defaults to a sibling `UniXNU-sm8850-common`. With just this device checkout, the command runs the board-only tests and reports the five checks that need common SoC sources. `CC` and `CXX` may select another compatible Clang toolchain.

The checks exercise CPU frequency selection and counters, DPU scanout and panel recovery, backlight calculations, the GPU controller and diagnostics, SPMI ownership, button-independent touch contact replay, and sensor and thermal policies. The host compiler uses a synthetic thermal fixture from `scripts/hardware/fixtures/`. Production thermal integration requires the applicable device inputs. `test-horae-thermal.cpp` requires the appropriate platform thermal policy header and is outside the portable test command.

Kernel-facing sources require the selected XNU headers and board integration. The host checks establish behavior with simulated inputs. Runtime qualification requires separate target tests.
