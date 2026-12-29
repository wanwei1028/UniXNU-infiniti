# A840 同机离线对比

本工具只读已保存的实验数据，使用 Python 3.10 及以上标准库。它不启动图形驱动，不连接设备，不调用旧插件。只裁决 Wave 1 与 Wave 2 的 PSO 延迟指标。单独的像素回读、主机 Metal、模型估算、CP 间隔都不能替代真机性能采样。

```sh
python3 -B test_benchmark.py --out "$OUT"
python3 -B readback.py "$CAPTURE_STDOUT" --exit-status "$CAPTURE_EXIT_STATUS" --out "$OUT"
python3 -B compare.py "$WINDOWS_JSONL" --out "$OUT"
```

- `test_benchmark.py` 只用带 `synthetic` 标记的合成数据。每次保留输入、测试日志与各次验证结果。内部计算结果始终标为 `fixture`。测试还实际调用两次命令行，要求它拒绝这批数据。
- `readback.py` 接收 `GradientReadback.mm` 的 `--verify-modes` 或 `--verify-system-modes` 的完整标准输出与真实进程退出码。它校验 xMetal 的 9 个组合或 Apple 参考的 6 个组合，包括每组 7,051,968 个输出像素、源与保护区，以及分层合成的 4 次绘制。结果只表示记录完整，不能给出耗时或证明设备身份。
- `compare.py` 每次新建带 UTC 时间与随机后缀的目录，保留 `report.json`、已读输入的 SHA-256、工具版本摘要、各窗口统计、72 项成对检查、未过项及波动超限的轮次。退出码 0 为该批数据的指标达到要求，1 为指标未过，2 为数据缺失、混杂或不可比。检查不完整的输入只记录已读取前缀的哈希。任何结果均不证明输入真实性，须保留原始诊断记录以复核来源。

## 窗口与顺序

文件采用 UTF-8 JSONL，每行一个独立窗口。只接收整数单位，拒绝浮点、布尔冒充整数、重复字段、额外字段、负时长、采样缺口及不完整记录。每行最多 16 MiB。

三个负载均与 `GradientReadback.mm` 一致，分别为 `gradient`、`composite`、`partial-redraw`。每个负载包含 6 条路径，每条恰好 5 轮，共 90 行。每轮先预热，再独立测不少于 1,000 帧。窗口顺序按时间判断，禁止重叠或复用快照。

| lane | origin | 用途 |
|---|---|---|
| `NativeMetal` | `device` | 独立原生对照 |
| `NativeAdrenoMetal` | `archived-device` | 只接受同机的 5 个可比历史窗口 |
| `xMetal-v1` | `device` | 旧版纯原生对照 |
| `sysmem` / `gmem` / `gmem-ubwc6` | `device` | xMetal v2 三路径，预先指定最后一条裁决性能 |

对于同一负载，历史窗口早于本次测试。每轮需完成 5 条现测路径后才开始下一轮。裁决路径与两条现测基线须交换先后次序，例如奇数轮按表、偶数轮逆序。若缺历史原始记录、历史读数口径不同，或未取得授权的独立基线数据，保持缺项，工具拒绝裁决。禁止通过重放同一窗口补齐。

## 每行完整字段

所有 `*_sha256` 均为小写十六进制 64 位非零摘要。窗口单独记录设备、环境与采集来源，避免统一写在清单中掩盖混测。

| 顶层字段 | 单位与约束 |
|---|---|
| `schema`, `chip`, `os_build` | 固定 `xmetal-a840-window-v1`、`0x44050a31` 以及实际 iOS 27 构建号 |
| `scene`, `lane`, `origin`, `round` | 取值如上，轮次为 1 至 5 |
| `capture_sha256`, `device_sha256` | 独立原始记录摘要、同一台设备的稳定匿名标识 |
| `platform_sha256`, `driver_sha256`, `workload_sha256` | 非被测驱动的平台与固件、实际加载的驱动二进制、场景与输入内容。不同基线的驱动摘要必须不同，每条路径跨轮相同 |
| `width_px`, `height_px`, `refresh_millihz`, `brightness_millinits` | 1272、2772、120000、实测固定亮度，单位为千分之一尼特 |
| `window_ns` | 同一校准时间轴上测量窗口的起止纳秒数组，排除预热、PSO 测试、像素回读。起点在首帧提交前，终点在最后一帧全部退役后 |
| `warmup_frames`, `cpu_encode_ns` | 正整数预热帧数，及逐帧 CPU 录制耗时的纳秒数组。不包含编译、等围栏或回读。数组长度定义测量帧数 |
| `gpu`, `pso`, `clock`, `gbif`, `energy`, `pixels`, `status` | 必须提供下列各对象的全部字段 |

### 帧时间与独立 PSO 实验

- `gpu.source` 固定为 `a840-frame-post-bv`，`gpu.ticks_hz` 为 19200000。`gpu.interval_ticks` 按帧列出 `[首个 GPU 起始戳, 所有 BR/BV 工作完成后的结束戳]`，长度与 CPU 帧数相同。允许帧间重叠，但两列均递增，计时序列不能长于整个测量窗口。当前 `../telemetry/read_trace.py` 读出的 CP 结束戳在 BR 等待 BV 之前，不能填入本字段。
- `pso.suite_sha256` 标识同一有序的编译输入集合。`pso.cold_ns` 与 `pso.cached_ns` 为同序的实际冷编译及缓存命中后创建耗时。每轮至少 20 对，P95 才有独立于最大值的秩。编译与热缓存测试在计量窗口之外执行。

### 频率、温度、流量与能量

- `clock.source` 固定为 `measured-clock-tsens`。`clock.samples` 各行为 `[相对窗口起点的纳秒, E核kHz, P核kHz, GPU kHz, E核毫摄氏度, P核毫摄氏度, GPU毫摄氏度]`。须直接观测，不能使用申请频点。首个偏移为零，末个等于窗口时长，采样间隔不超过 100 ms。各频率按前一个采样点持续时间加权。相同负载的三个时钟分别比较，默认最高均值不超过最低均值的 103%，各传感器最高最低之差不超过 2°C。这两项是工具默认口径，可在采集前固定 `--clock-drift-permille` 与 `--thermal-spread-mc`。报告保留实际限值。
- `gbif.source` 为 `a840-gbif`，`window_ns` 与顶层完全相同，`exclusive` 为 `true`，`foreign_submissions` 为零。`events` 只接受经板级确认的 2 端口 `[34,35,46,47]` 或 4 端口 `[34,35,46,47,112,113,124,125]`。`start_beats` 和 `end_beats` 按该顺序提供两端 64 位原始快照，`generation` 包含两端同一非零计数器代次。
- `gbif.calibration` 包含单值 `generation`、`bytes_per_beat`、数组 `known_bytes` 和 `measured_beats`。后两者按读、写两项排列。32 字节每 beat 必须有同代次、已知读写量的独立校准，读写误差各不超过 5%。对窗口先做差，再按方向求和，最后除以完成帧数。重置、回绕、零流量、代次变化或端口数量变化均不能计量。
- `energy.source` 为 `external-meter` 或 `calibrated-rail`，`scope` 为 `device`、`soc` 或 `gpu`。`meter_sha256` 记录仪表与校准标识，`window_ns` 与顶层相同。`start_uj`、`end_uj` 是累积能量的微焦耳读数。全批次须保持同一仪表、范围与时间对齐。报告转换为纳焦耳每帧。

### 正确性与稳定性

- `pixels.checked` 是独立回读的整数输出像素总量，须为 7,051,968 的正倍数。`mismatched`、`source_errors`、`guard_errors` 均须为零。`expected_sha256` 与 `actual_sha256` 对相同次序的 RGBA、BGRA 有效字节分别计算，要求独立期望与实测逐字节一致。
- `status` 全部为非负整数。必须包括 `completed_frames`、`peak_in_flight`、`ib2_batches`、`repeated_upload_pages`、`faults`、`resets`、`timeouts`、`hangs`、`replays`、`lost_records`、`throttles`。所有路径不能有丢失帧或上述运行错误。v2 三路径另要求在途峰值为 2 或 3，存在 IB2 批次，重复上传为零页。

## 计算方法与裁决

每轮分别计算 CPU 平均值与 P95、GPU P95 与 P99、读写各自与合计字节每帧、能量每帧、冷编译和缓存 PSO 的 P95。分位数按升序取第 `ceil(p * n)` 个样本，不做插值。对每个负载和每条基线，逐轮计算 `100 × (1 − 候选 / 基线)`，取 5 个成对降幅的中位数。门槛用精确分数判断，最后才格式化显示。

- CPU 平均编码耗时至少降低 25%，GPU P95 至少降低 10%，每帧能耗至少降低 15%。
- 将多层合成和局部重绘预先定义为带宽密集负载。每帧 GBIF 读写合计至少降低 20%。梯度场景同样汇报读写量并检查回退。
- 冷编译 P95 至少降低 20%，缓存 PSO 创建 P95 至少降低 30%。
- 任一轮上述指标、CPU P95、GPU P99 或 GBIF 合计回退超过 3%，即使中位数达标也判失败。所有窗口的正确性和稳定性逐个检查。

工具不推断频率因果关系、实际扫描输出、桌面接管、PSO 命中率、长期稳定性及应用覆盖率。缺少合格的整帧 GPU 完成戳、GBIF 或能量测量时，任何离屏通过记录都不能生成性能结论。
