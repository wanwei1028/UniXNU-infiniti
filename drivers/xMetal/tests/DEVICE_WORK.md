# 默认设备与离屏回读

在机型仓库根目录执行以下命令。编译步骤只在主机产生文件。把 `out` 指向独立输出目录。依赖 iPhoneOS SDK 27 及 Metal 工具链。

```sh
set -eu
out=$(mktemp -d)
src=drivers/xMetal/tests
fixture=../UniXNU-sm8850-common/gpu/xMetal/fixtures/draw.metal
xcrun --sdk iphoneos metal -target air64-apple-ios27.0 -std=metal4.0 -O3 -c "$fixture" -o "$out/draw.air"
xcrun --sdk iphoneos metallib "$out/draw.air" -o "$out/draw.metallib"
xcrun --sdk iphoneos clang++ -target arm64e-apple-ios27.0 -std=c++17 -fobjc-arc -fblocks \
    -Wall -Wextra -Werror -O2 -fstack-protector-strong "$src/MetalEntry.mm" \
    -framework Foundation -framework CoreFoundation -framework Metal -framework IOKit -o "$out/identity"
xcrun --sdk iphoneos clang++ -target arm64e-apple-ios27.0 -std=c++17 -fobjc-arc -fblocks \
    -Wall -Wextra -Werror -O2 -fstack-protector-strong -DXMETAL_VERIFY_DEVICE_WORK=1 "$src/MetalEntry.mm" \
    -framework Foundation -framework CoreFoundation -framework Metal -framework IOKit -o "$out/offscreen"
xcrun vtool -show-build "$out/offscreen"
xcrun lipo -archs "$out/offscreen"
xcrun otool -L "$out/offscreen"
xcrun nm -uj "$out/offscreen"
shasum -a 256 "$out/identity" "$out/offscreen" "$out/draw.metallib"
```

两种程序均只通过 Metal 系统工厂取得设备，均不链接本地驱动、直接打开用户客户端或手动加载插件。平台需要自行选择已合法安装的驱动。设备和客户端签名、安装及运行环境由受支持的系统测试流程负责。

1. 在已有的 iOS 27 实验环境中先运行无参数 `identity`。要求退出码 0 且 `factoryIdentityObserved` 为真。核查本次启动内默认设备、设备列表、插件归属、双协议声明、A840 硬件属性和父子双向 registryID。直接匹配父服务不足以通过。
2. 使用 `offscreen <draw.metallib 的本机路径>`。它独立重做上述检查，只有成功后才向该实例发出工作。要求 `factoryStatus=0`、`status=0` 和 `workVerified=true`。完成两条命令缓冲，校验 6144 字节跨页拷贝、源和前后保护区，以及 64×32 BGRA 的 2048 个像素。三角形恰好覆盖 1024 像素，其他像素保留加载值。结束后再次检查系统默认设备和服务身份。
3. 身份失败时工作计数为零。退出码 14 表示首个工作阶段失败，查看 `workStage`、`workError`、`completionTimeout` 和已校验的计数。每个已提交命令的完成通知最多等 5 秒，工厂和驱动同步调用本身仍需外部测试超时。退出码 15 表示回读后系统设备或服务已变更。退出码 64 表示参数数量不正确。

此结果仅说明该进程的工厂和离屏工作。插件二进制身份、系统合成、SpringBoard 选择、显示输出、刷新率、功耗和相对性能均需单独核验。

## 独立主机基准

以下测试使用主机真实 Metal 设备检验工作负载与像素期望，不参与 iOS 设备选择。

```sh
xcrun --sdk macosx metal -target air64-apple-macosx27.0 -std=metal4.0 -O3 -c "$fixture" -o "$out/host.air"
xcrun --sdk macosx metallib "$out/host.air" -o "$out/host.metallib"
xcrun --sdk macosx clang++ -std=c++17 -fobjc-arc -fblocks -Wall -Wextra -Werror -O2 \
    "$src/test_device_work_reference.mm" -framework Foundation -framework Metal -o "$out/reference"
MTL_DEBUG_LAYER=1 "$out/reference" "$out/host.metallib"
```
