# MTU 185 次级歌词验收

## 运行范围

PlayerAgent 保持 OFF。仅在已运行、可调试的服务上，通过具备 DUMP 权限的 adb shell 临时选择策略。只影响已协商到 185 的翻译和罗马音 Start、Part、End。试验按 OFF → WINDOW → TARGET 分档进行，任意阶段出现控制异常、重连异常或错词时立即发送 OFF。进程重启回到 OFF。切换策略不会解除当前连接代的故障保护。

~~~sh
adb -s "$SONY" shell am broadcast -n com.example.playeragent/.debug.SecondaryPacingReceiver -a com.example.playeragent.debug.SECONDARY_PACING --es mode WINDOW
adb -s "$SONY" shell am broadcast -n com.example.playeragent/.debug.SecondaryPacingReceiver -a com.example.playeragent.debug.SECONDARY_PACING --es mode TARGET
adb -s "$SONY" shell am broadcast -n com.example.playeragent/.debug.SecondaryPacingReceiver -a com.example.playeragent.debug.SECONDARY_PACING --es mode OFF
~~~

配合服务日志确认策略确实切换。广播返回成功本身无法证明发送已加速。目标周期从 20 ms 起，每累计 20 次连续快速回调下降 2 ms，最小 10 ms。TARGET 在成功回调后扣除已用 RTT，保留至少 2 ms。异常 RTT、提交拒绝、GATT 错误或超时时保留更长的退避和 ATT 静默。

OFF 的次级歌词仍在回调后预留完整间隔。MTU 185 下已有就绪控制排队时，回调可立即移交给控制，下一片仍受同地址截止时间和 ATT 静默约束。所有策略保持单包在途。超时、拒绝、错误或总回调耗时达到 60 ms 时，加速策略在本连接与 MTU 代次停止加速。修改策略不能清除此状态。

## Android 自动化

在仓库根目录执行。使用专用且未安装 PlayerAgent 的 AVD。工具会为该 AVD 安装两个测试 APK，收集证据后卸载。常规 sony-room 保留一次短测，GitHub Actions 仅在计划或手动工作流内单列长测。

~~~sh
python3 tools/ci/android_device.py collect
python3 tools/ci/android_device.py mtu185-sample --serial "$AVD" --artifacts /tmp/mbc-sample
python3 tools/ci/android_device.py mtu185 --serial "$AVD" --artifacts /tmp/mbc-formal
python3 tools/perf/mtu185/report.py /tmp/mbc-formal/mtu185/mtu185.jsonl
python3 -m unittest discover -s tools/perf/mtu185
~~~

每次选择新输出目录。长测独占模拟器，串行轮换 OFF、WINDOW、TARGET 和注入 0、8、20 ms。冷组每次创建新连接状态，热组按策略和注入延迟单独复用队列，熔断也保留。每格 3 次预热和 30 次正式测量。sample 只给热组预热一次，每格正式测量一次，始终不能判定正式通过。

夹具为翻译 120 行，每行 24 个中文字符，12 位 trackId 与 8 位 transferId。采用真实 Android JSON、分包器、队列、线程和时钟，替代 GATT 写入并在校验后延迟回调。首包后排历史，第六包时插控制。首包到末包为两次提交之差，包含抢占，排除组包、最后回调、UI 和真实无线链路。队列压测没有生产服务的 15 秒取消，统计 6/10/15 秒越限时必须保留该区别。

记录见 mtu185.jsonl、summary.json、benchmark.xml、commands.log。错误退出前保存失败行；整组缺失、重复、非法数值、错包、控制重复、抢占顺序错误均失败。p50/p95 用成功样本最近秩，分母固定，失败和缺样独立列出。性能恶化超过 10% 或出现熔断时，报告要求复核。运行器不自动把重跑拼进原样本。脚本退出成功只表示结构及功能正确，另看 qualifiedQueueRun。组包对比保留 `tools/perf/round4` 的历史基线。新增的 `secondary-prepare.jsonl` 在同一 APK 内对比此前按码点二分试编码和当前按 JSON 转义字节预算切分。每次传输用 Android JSON 计算一次空文本包头，按行号与片号的十进制位数修正预算，分片总数十进制位数增加时重算，发送 Start 前仍逐帧实际编码校验。不同 MTU 分组报告，不能把组包加速比套到发送全程。详见 [配对数据的采集与汇总](../../../docs/CI_VALIDATION.md)。

### 读取调度诊断

* `maxRttMs` 为最大提交至队列处理回调时间，保护判断仍用这段总耗时。`maxEntryMs` 为提交到回调入口，包含模拟延迟和外部调度。`maxDispatchMs` 为入口到队列处理。三项峰值可能来自不同包，不能把两项峰值相加还原 RTT。
* `backoffFrame` 从 1 起，0 表示本次未观察到保护。`backoffEntryMs` 和 `backoffDispatchMs` 属于该包。结合 `breakerAtStart` 判断本次触发或继承保护。热连接按轮次和预热顺序核验，首包已受保护的记录不能重复计为新故障。
* `plannedMs`、`quietMs` 和 `lateMs` 分别展示计划间隔、观察到的静默等待和超过计划时刻的延后。等待可能重叠。控制、其它任务、调度延迟都可能形成延后。
* 老记录缺少分段时仅按原指标回放。新记录缺部分字段、混入无分段记录、冷热保护前后矛盾，均按不完整处理。正式复测使用新目录，保留触发告警的原始结果。

## 真机验收

~~~sh
python3 tools/perf/mtu185/hardware.py "$EVIDENCE"
python3 tools/perf/mtu185/hardware.py "$EVIDENCE" --run-v4 --sony "$SONY" --iphone "$IPHONE" --builds "$BUILDS"
~~~

第一条只读本地证据，缺证据返回 2。第二条会真实切歌，限已准备好的专用测试设备和新目录，按顺序调用 realtime_latency_v4_test.sh，NEXT 30、PREVIOUS 30、快速切换 100。必须保留三个目录 next、previous、fast 的 report.json、acceptance.json 及原始日志。沿用 V4 对可信时钟、操作次数、控制、媒体 SLO、正确性和稳定性的判定。再次评估时运行第一条。

以下两份输入需由实机测试采集和核对。旧版 Android 缺少 UI 日志时应使用外部实测或标为缺证据。不能拿模拟器数据、服务端提交完成、墙钟相减或单侧推断代替。

* hardware.json 记录同一 build，sonyQuick 和 iosQuick 分别填实际通过的必选数 8、6，concurrentSeconds 至少 1800。workload 列出 translation、maintenance、history、artwork、control、A-B-A。stabilityClean 反映整个并发时段的检查结果。transitions 记录 OFF、WINDOW、TARGET、OFF 的实际顺序。midTransferOff、singleControl、resumedWithoutRestart、coldOnReconnect、breakerVerified 应有日志证据，逐一填写布尔值。
* transfers.jsonl 每行有唯一 sampleId、build、receiver（legacyAndroid、iOS、Android）、negotiatedMtu（实际 185、247、517）、peers（1 或 2）、profile（cold 或 hot）、policy、mode（translation）、physical、clockTrusted、correctDisplay。时间用同一接收端单调时钟，firstMs、publishMs 和 uiMs 从同一次请求起算，maxProgressGapMs 只统计有效进度，historyMs 和 mainLyricsMs 记录同场表现。timeouts、retries、disconnects、falseReconnects、wrongLyrics、duplicateControls、writeTimeouts、overlap 均填实际次数。失败同样保留，不得补零。
* 每种组合单列，至少 30 条，设备无法协商到某个组合时保留 INCOMPLETE。每条均要求首包与有效进度小于 3 秒，旧 Android、iOS、新 Android 分别严格小于 6、10、15 秒。185 TARGET 的 UI p95 不超过 8 秒，其他 MTU 的 UI 及全部组的历史与主歌词 p95 比同条件 OFF 恶化超过 10% 时复测。
* 日志按 transferId 关联。Sony 的 waitReadMs、prepareMs、validationMs、queueMs、spanMs、lastCallbackMs 和接收端 firstMs、requestToPublishMs、requestToUiMs 分阶段查看。waitUnionMs 只合并已观测到的调度等待，RTT 已包含提交及部分线程调度时间，不能直接加到同步调用耗时上。UI 消费表示歌词视图已收到数据，最终正确显示仍需画面核验。协议无请求序号，未见过的迟到 Start 和排空期后同地址极晚回调不能仅靠本地代次完全识别。
