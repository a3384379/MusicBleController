# CI 验证与证据

`.github/workflows/build.yml` 对两个 Android 模块分别执行 `testDebugUnitTest`、`lintDebug` 和 `assembleDebug`。两个模块及下列设备组分别运行，某一组失败不会取消其余组。

Android API 35 模拟器执行 `tools/ci/android_device.py`：

- `controller-history`：历史仓库、协议和日志设备测试。
- `controller-ui`：导航、历史与完整歌词 Compose 交互、系统媒体通知及歌词时间线和高亮对照。
- `sony-room`：真实 Room 统计和事务、增量日志列表、BLE 优先级与分包、MTU 185 队列短测。
- `sony-denied` 验证蓝牙权限拒绝时的两条前台服务路径。每个被拦截的广播都检查服务未运行、未注册。日志读取在时限内等待四条权限拒绝和 STOP 回执同时可见，STOP 必须返回 `stopped=false`。直接拉起服务的场景仍等待系统前台提升期限并检查崩溃和重启。
- `sony-granted`：授予蓝牙权限、拒绝通知权限的恢复测试。

`python3 tools/ci/android_device.py collect` 从两个模块的 instrumentation 源码收集测试，并检查每项恰好属于一个组；未登记的新测试、重复或不存在的选择器会使 CI 失败。每组运行前安装 debug APK，权限组通过 adb 在目标进程外修改权限。所有组都检查 XML，要求每项预期测试确实出现一次，任何 skipped、失败、额外或缺失测试都使组失败。权限回归读取模拟器当前的系统前台提升超时并等待其完整期限，CI 不修改该系统值。设备能力或授权状态不满足测试时，失败应据实处理，不能将 assumption 跳过当成通过。

本地运行 `python3 tools/ci/android_device.py <group> --serial emulator-5580 --artifacts <directory>` 时，`--serial` 显式选择目标，也可用 `ANDROID_SERIAL` 指定；两者同时存在时命令行优先。仅在 adb 设备列表恰好有一台在线设备时可以省略；多台、缺失、离线或未授权均在安装前失败。脚本为所有设备操作指定 adb `-s`，并给每个 Gradle 子进程设置同一 `ANDROID_SERIAL`。项目使用的 AGP 8.5.2 中，安装任务与设备测试任务均读取该变量选择设备。测试会安装 debug 包，权限组只接受隔离模拟器并会修改 PlayerAgent 的运行时权限。`collect` 仅读取源码，不访问设备。各组保留独立命令日志、XML、HTML、logcat、屏幕截图以及 debug 应用 cache 的 tar；cache 中包含测试保存的截图和 Room 查询证据。截图/cache 获取属于尽力收集，空文件并不证明截图成功。

macOS 分别执行 `sonyMusic` XCTest 和 `LyricsReadingUITests` 真实 UI 交互。`tools/ci/ios_simulator.py` 优先从可用 iOS runtime 的已有 iPhone 列表选择机型。空白环境从可用系统按版本由新到旧，选择其支持列表中的首个 iPhone 机型。每次只启动新建的临时模拟器，若创建返回已有设备标识则直接退出，不启动或删除该设备。记录所选机型及 runtime，最多重试一次 **测试开始之前** 的模拟器启动，分别保存启动日志。测试失败仅在 xcresult 的 summary、测试树和日志共同证明唯一错误是运行器建立连接前挂起、没有业务用例执行时重启模拟器并重试一次；其他失败、缺少结果或判定不明均直接失败。首轮和重试的日志、xcresult、截图与 `infra-retry.json` 均保留，重试前提取的 summary 和测试树也会保存。每个 scheme 有独立 job 和独立产物。示例：

```sh
python3 tools/ci/ios_simulator.py sonyMusic --artifacts /tmp/music-ci
python3 tools/ci/ios_simulator.py LyricsReadingUITests --artifacts /tmp/music-ci
```

Python CI 还运行 `tools/ci/tests`、`tools/deploy/tests`、`tools/android-smoke-tests/tests`、`tools/smoke/tests`、`tools/perf/round4` 和 `tools/perf/mtu185` 的 unittest。CI 脚本行为测试用假进程验证启动重试上限、业务失败不重跑和首轮证据保留；它们不代替模拟器测试。所有产物上传使用 `always()`，但若 runner 在产物生成前终止，可能没有可上传的文件。

## 性能对照与长测

普通设备组包含正确性断言。计划或手动触发时，Android 在 Gradle 卸载测试包前单独运行对照方法，要求每个选择器恰好执行一个测试，随后从应用私有目录取回原始记录。Sony 组保留历史 round4 基线，并另存本轮组包对照。控制器组单独存储行定位与逐字高亮对照。iOS 的 `sonyMusic` 组每次均从测试日志提取 `BENCH_KARAOKE`，重试前的空日志不会计入样本。

在仓库根目录可重新汇总下载的产物。每个目录仅放同一次运行的数据。

```sh
A=ci-artifacts/android
I=ci-artifacts/ios/sonyMusic
python3 tools/perf/round4/report.py "$A/sony-room/round4.jsonl"
python3 tools/perf/mtu185/paired.py prepare "$A/sony-room/secondary-prepare.jsonl"
python3 tools/perf/mtu185/paired.py android-lyrics "$A/controller-ui/lyric-render.jsonl"
python3 tools/perf/mtu185/paired.py ios-lyrics "$I"/*-test.log
python3 tools/perf/mtu185/report.py "$A/mtu185/mtu185.jsonl"
```

三种新增配对对照各按负载检查 30 对样本，记录两版中位数、最近秩 P95 和新版本较快的对数。主指标按单调时钟计算经过时间。Android 两项另以 `threadCpuNs` 记录执行线程 CPU 时间，`threadCpu` 按相同口径汇总。两者差值还可能包含 GC 暂停、等待和时钟误差，不能全部归入系统调度。历史记录可完全省略线程数据，同一次运行不能混用。分包检查每种 MTU 的分片数，高亮检查固定工作量和输出校验值。缺失、重复或格式异常会使验证失败。耗时包含夹具声明的计算步骤，不涵盖屏幕绘制、无线传输和用户操作。

单独的 `mtu185` 作业只在计划和手动运行时执行。在查看完整性与正确性之后，还应检查 `qualifiedQueueRun`、`rerun` 及首次触发保护的回调分段。详见 [测试范围和真机验收](../tools/perf/mtu185/README.md)。

模拟器 CI 不代替仓库规定的本地 smoke 或 iPhone + Sony 真机业务验收。需要独立记录设备、实际操作、报告和未覆盖场景。
