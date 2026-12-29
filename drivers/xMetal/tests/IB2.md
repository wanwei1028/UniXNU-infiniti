# IB2 与 VSC 离线联合检查

在含 A840Visibility 的 xMetal 编译器构建后运行。参数分别指向共享内核、SoC 仓库、xMetal 编译目录和测试输出目录。

```sh
python3 -B drivers/xMetal/tests/verify_ib2.py \
  --framework ../UniXNU --soc ../UniXNU-sm8850-common \
  --compiler "$BUILD" --out "$OUT"
```

在上面的命令中追加 `--estimated-fragments`，可检查自动选路的 12 组额外输入。构建驱动时给 `scripts/check-xMetal.py` 加同名选项，调用方同时定义 `XMETAL_ESTIMATED_FRAGMENTS=1`。在本地 `xMetalRenderPassDescriptor` 选择 `Automatic`，用 `estimatedFragments` 传入所有绘制预计覆盖的片元总数，双目标也只统计一遍。

共享纹理仅用作颜色目标并且要求 Load/Store 时，现有规划器比较两条路径的未压缩读写字节数。估算缺失、越界或字节数相等时沿用 Sysmem。私有压缩布局、局部 renderArea 和显式指定的模式保留原有约束。第 83 套四层裁剪共 10,480,000 个片元，双目标模型给出 Sysmem 83,840,000 字节、GMEM 56,415,744 字节。这些是模型输入和估算值，实际带宽需用真机计数器测量。

同时启用 `--vsc --estimated-fragments` 可验证未传估算的绘制。整组均为四顶点三角带时，驱动累加每次绘制冻结的裁剪面积作为片元数提示。单个线性 Load/Store 颜色目标使用 `RenderTarget | ShaderRead` 时也可自动估算，要求单采样且无局部区域、纹理视图或紧凑行布局。允许 ShaderWrite 的目标不走这条新增路径。四层大面积叠绘可触发分箱，窄裁剪、混合三角形和两层等成本用例保留 Sysmem。原有绘制区域和裁剪指令不变。

`--estimated-fragments` 还会合并同一保留式 blit 编码器中相邻且完全相同的私有纹理拷贝。测试直接解析 LOAD/STORE 包，确认共享上传、共享回读、不同区域、跨编码器、借用资源、夹有线性拷贝或栅栏时仍保留两次操作。

## 串行 VSC

给 `verify_ib2.py` 加 `--vsc` 会编译 `ControlVariants.metal` 并运行 `test_vsc.mm`。驱动通过 `scripts/check-xMetal.py --compiler "$BUILD" --vsc` 启用相同路径。两者默认都关闭 VSC。

同一命令缓冲区中的多个渲染编码器可分别分箱。每组要求完整绘制区域、超过两块的单采样 GMEM 颜色目标、同一驻留变换顶点程序。深度、模板、查询、帧缓冲读取和正在比较 SYSMEM/GMEM 耗时的组保留直接回放。独立分箱 VS 使用原驻留 BO 的剩余空间，容纳不下就保留常规绘制。分箱 IB2 只输出位置，沿用原 VS 常量上传区和属性编号。每块绑定独立可见性掩码，再重放同一个渲染 IB2。全部串行运行在 BR，保持 LOAD/STORE，无 BV 并发。

测试从 3072×4096 命令流核对两套程序地址和机器码、常量、四块掩码、溢出写回目标和 scratch 范围。每组独占一份 scratch，绑定实际提交的栅栏，保留到批次退役。新增分箱使用每批 4 MiB 的预算，初始步长可容纳六组，第七组直接回放。单组溢出仍可按原规则增大步长。测试覆盖两个物理栅栏、同批不同组各自溢出，以及首组溢出后第二组保护区损坏仍隔离会话。1272×2772 单目标保留原路径。上机验证需检查真实可见性流、溢出反馈和逐像素一致性。

## 渲染段间同步

`test_packed_barrier.cpp` 在 FIFO 合并模式下逐字检查 SYSMEM 和 GMEM 渲染根的开头与结尾。前一段每个根已清理颜色或 resolve 缓存、发出 CACHE_CLEAN 并等待空闲。下一根先清理并失效颜色和深度 CCU、失效 UCHE，再等待空闲和切换分区。满足这些条件的纯渲染边界可复用原有同步。若前段或后段需要 CP 拷贝、GPU 常量搬运、查询或存储写入，保留完整屏障。测试还核对时间戳混合段两侧的 21 字屏障、未开启合并时的物理提交，以及超过每次提交 128 个 IB 上限的拆分。IB2 内部的帧缓冲读取同步保持独立。

## 默认 IB2

脚本用 iOS 27 Metal 工具链编译 `fixtures/draw.metal`，在 macOS 上分别以优化、ASan/UBSan 和 TSan 方式构建板级驱动及主机传输层。每次均走 xMetal 的命令编码、地址管理、程序驻留、分组和提交。只在软件传输层收到 WaitFence 后检查 BO，未执行任何 GPU 绘制，不产生像素、功耗、带宽或速度结论。

- 单目标 1272×2772 分别检查 Sysmem、GMEM、GMEM + UBWC。3072×4096 触发 4 块，局部重绘只覆盖 1 块。128 次绘制共用一个只读命令 BO，超过 128 次须整批拒绝。真实上限来自 `NativeAdrenoAbiMaxBuffers`。
- 用 `adreno_pm4.xml:875–889,916–929` 的字段独立解析 type-4 和 type-7 包。验证 VS 与 PS 驻留字节、每次绘制的 scissor、VFD 起点、顶点映射、实例和图元数。每块重复使用完全相同的 IB2 跳转，子流不得出现 WFI、嵌套 IB、缓存操作或瓦片窗口改写。另在内存副本上制造 124 处破坏并验证拒绝。
- 将真实子流地址、字数及目标分配送入只读的 `A840VisibilityAudit.hpp`。仅为测试提供一段未绑定的 VSC 地址范围，所有 TileDraw 包均与真实 IB1 逐字比较。现有普通绘制在每块设置 `CP_SET_VISIBILITY_OVERRIDE=1`，在每次绘制重置 `VFD_RENDER_MODE=RENDERING_PASS` 并绑定片段着色器。因此 `CP_DRAW_INDX_OFFSET.VIS_CULL=USE_VISIBILITY` 不能单独证明硬件分箱已经工作。分箱绘制依赖继续留空，BR/BV 并发继续拒绝。
- 独立构建 `test_ib2_capacity.cpp`，直接调用现有发包函数，核对 4 种普通绘制和 7,128 种变换绘制的子流字数上限。检查纹理表、可变属性、32 项插值表、双阶段常量区间、越界元数据以及 216 个达到预留上限的样本。这个上限仅用于分配空间，原有包校验、BO 范围和来源检查全部保留。
- 首次绘制沿用默认裁剪，后续显式设窄区时，跨块 IB2 入口必须恢复全屏。覆盖横向、纵向各两块，完整四块，连续两次默认裁剪和 128 次绘制。单块局部更新与 Sysmem 不添加恢复包。逐项检查首尾范围、子流字数与按页分配的实际大小。
