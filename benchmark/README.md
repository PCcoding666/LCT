# 字幕回归

日常回归运行 `cd macos && ./Scripts/run_tests.sh`。CI 的 macOS build-test 也执行这条命令。只看字幕用例可在仓库根目录运行

```sh
(cd macos && swift test --filter 'Caption(PipelineBenchmark|BoundaryBenchmark|Reference|Backpressure)Tests|QwenRuntimeTests|TranslationQuality(Service)?Tests')
```

## 每次必跑的检查

测试直接使用应用的断句器、Qwen 时间策略、Silero 的流式状态机、翻译队列、流式解析器和窗口数据。固定语音概率和本地 HTTP 响应替代两个模型。无需录音权限、模型文件或 Ollama。

| 输入 | 失败条件 |
| --- | --- |
| 4 秒连续语音，32 ms 一帧 | 首次预览调度偏离 512 ms，或 4 秒内调用次数偏离 4 次 |
| 句中停 192、288、384 ms，句间停 480、640 ms，随后有 320 ms 的独立回答 | 多切、漏掉短答、边界偏移，或确认停顿超过 450 ms |
| 14 秒长句，接近上限时有 192 ms 停顿，或完全不停顿 | 提前强制切开、没有优先使用末尾两秒内可用的停顿，或无停顿时被积压批次推迟切点 |
| 模拟单次识别很慢，或等待处理的新音频达到半秒 | 重做过时的预览、慢段阻断下一句首稿，或停止时允许等待超过 6 秒 |
| 每 100 ms 更新一次，共 12 次，HTTP 立即返回 | 首条草稿译文晚于 700 ms、混入历史或定稿后仍残留 |
| 中文逐步改口、英文最终修订、版本号 | 提前提交新标点、修订后丢失定稿或切开小数 |
| 双路同词、队列积压、清空、悬浮窗 | 丢失另一声道的译文、重放过期草稿、清空后回填或浮窗没显示已有草稿 |
| 说到一半按停止、改口只剩标点 | 未译完的正式行被取消、最后一句丢失、原来的译文重新出现 |
| 有参考断句的英文识别序列，含改口、缩写和独立短答 | 句中切断、撤回、多余碎片任一非零，或正式行与逐句参考不符 |
| Qwen 在默认聊天翻译下发出首条短预览 | 预览携带大量历史示例、丢失术语约束，或直接把精简预览当作正式译文 |
| Qwen 在临时识别中误加句号、定稿时改写 | 没有及时显示预览，或识别器确认前已有正式行、导出记录或历史 |
| 参考稿对齐，含识别器误加句号与边界处漏词 | 误加句号掩盖句中切断，或漏词使无法对齐的边界被计入分母 |
| 超长英文、无标点长句、句中出现临时句号 | 过早定稿、丢词、不给后续修订留空间 |
| 模拟 16 GB 与 24 GB 设备、积压和音频溢出 | 16 GB 配置的首次预览调度偏离 512 ms、10 秒连续讲话的常规预览偏离 4 次、内存警告时未减少至 3 次、严重时仍生成预览，或溢出后仍无法结束 |
| 慢响应、超时、积压恢复、重复重试、指定的 Qwen 不可用 | 超时旧回调覆盖新内容，积压时仍处理多余草稿，正式行被丢弃或重复，重试重启录音，或悄悄换引擎 |
| 英译中固定样本，含大小写及标点变体、ACL/PCL 方向、缩写的其他含义 | 2 个原文回显或 5 个术语冲突有漏检，正确译文被误判，或纠正失败仍把结果当作成功 |

这些预算用于检测调度和分段退化。700 ms 从收到第一条识别结果计起，包含本地测试进程调度和流式解析。它不包含真实模型推理。日志中 `LCT_CAPTION_` 开头的行提供各项读数，断言失败会使回归命令失败。`LCT_CAPTION_QUALITY` 统计的是刻意放入的错误被检出的数量。真实回放则要求最终译文的原文回显与术语冲突都为零。

Qwen 按 32 ms 一帧检测语音。首次尝试在 16 帧后进行。若只有呼吸声、标点或空白，约 400 ms 后可补一次，积压或内存严重不足时不补。短暂停顿需要连续 13 帧静音（416 ms）才确认。连续讲话满 14 秒时，优先回看最近 2 秒内至少 160 ms 的停顿，切点后的音频留给下一段。没有合适的停顿时仍可能在句中切开。

在 16 GB 及以下或内存告警时，单次预览识别耗时达到 750 ms，就先省去这一段的后续刷新，下一段仍正常尝试首稿。已有半秒更新的音频在排队时，先处理音频。停止采集时，识别收尾从 2 秒起，按待处理音频的整秒数增加，最多等 6 秒。翻译请求的超时仍按设置执行。

默认聊天翻译对不超过 80 个字符的 Qwen 预览省略历史示例，仍用允许的上下文判断术语。定稿按正常设置重新翻译。自定义提示词和 TranslateGemma 请求保持原格式。

## 在 Mac 上跑真实模型

使用已安装的 Qwen3-ASR、已启动的本机 Ollama 和已下载的 `qwen3.5:4b-mlx`。从仓库根目录运行

```sh
python3 benchmark/run_caption_replay.py
```

脚本在临时目录用 macOS Samantha 合成三句英文，加入两次句中停顿和两次句间停顿。它对同一份音频执行三次 Release 回放，默认要求每轮恰好输出三行，结束后删除临时音频。指定本地英文音频后，只有传入 `--expected-rows` 才检查行数。下面两条命令分别适用于已知行数的短样本和需要逐段测量的长录音。上限为示例，比较版本时请固定音频、负载、模型版本、轮次和验收值。

```sh
python3 benchmark/run_caption_replay.py --audio /path/to/three-sentences.wav --runs 3 --expected-rows 3 --max-first-ms 2000

python3 benchmark/run_caption_replay.py --audio /path/to/lecture.wav --runs 3 --include-turns \
  --max-turn-p50-ms 2000 --min-under-2s-rate 0.5 \
  --max-turn-p95-ms 3000 --max-inside-cut-rate 0.05 --max-revoked-rate 0.02 \
  --max-revoked-with-translation 0 --max-backlog-events 0 --max-memory-warnings 0
```

每次回放都先预热模型，然后按 20 ms 的节奏把 16 kHz 单声道音频送进 Qwen3-ASR，经过真实断句、队列和本机英译中，观测主窗口订阅的数据。测试不启用系统采集和麦克风，不保存历史，也不改用户设置。脚本只输出数值指标及简短错误信息，避免把测试日志、语音文本或本地路径带入报告。

### 逐段检查首译延迟

长录音示例要求每轮都达到以下两项门槛。只要一轮失败，脚本就以非零状态退出。两个参数可以独立使用，无需开启 `--include-turns`。

- `--max-turn-p50-ms 2000` 要求每段都有首译读数，且本轮逐段首译延迟的 P50 不超过 2000 ms。
- `--min-under-2s-rate 0.5` 要求至少一半语音段在 **严格小于 2000 ms** 时出现译文。恰好 2000 ms 和没有首译读数的段都计入分母，均不计入分子。例如 4 段分别等待 1450、1999、2000 ms 和缺失时，比例为 2/4，单独的比例门槛通过，P50 门槛因缺少读数失败。零段时两项门槛均无法通过。

每个有识别结果的语音段只计一次，拆成多条字幕后也只用该段最早出现的译文。比较版本时请固定音频范围，核对 `turns`、`rows`、`turnTimingsMs` 中的语音起点和参考稿覆盖率。合并或漏掉语音段会减少计时起点，可能让首译看起来更快。不能靠减少分段通过验收。段数或起点明显变化时，先对照原音确认各句都被识别和翻译。已知字幕行数的样本可用 `--expected-rows` 固定行数，它不检查语音段数。

### 用参考稿检查句中切断

将本段音频对应的英文原文保存为 UTF-8 纯文本，每个非空行写一个完整句子，按说话顺序排列，去掉时间码和字幕显示产生的换行。若音频截取自长视频，参考稿也要截取相同范围。可以在每轮回放中限制切入参考句内部的边界比例。

```sh
python3 benchmark/run_caption_replay.py --audio /path/to/lecture.wav --runs 1 \
  --reference /path/to/lecture.en.txt --max-reference-cut-rate 0.05
```

脚本通过 `LCT_CAPTION_REFERENCE` 将文件路径交给本地测试，不输出原文。测试按词对齐，忽略大小写和识别器猜测的标点。只有字幕行间边界两侧的词都与参考稿中连续的词匹配，才计入分母。若这两个词属于同一参考句，就计一次句中切断。

省略 `--reference` 时跳过外部比对，四个参考计数为 0，两个比例为 `null`。设置 `--max-reference-cut-rate` 后，缺少参考稿或某轮没有可对齐的边界都会使脚本失败。对比两个版本时先看 `referenceCoverage`，覆盖率低时，即便切断率低也可能只是大量边界无法对齐。

## 如何读回放结果

判断说话后通常要等多久，先看 `turnFirstP50Ms` 和 `under2sRate`，再看 `turnFirstP95Ms` 和 `turnsOver3s` 了解慢段的情况。每轮一行 JSON，最后一行汇总多轮的文件首译时间。轮内百分位按最近秩计算，取升序第 `ceil(p × n)` 个读数。

| 输出 | 含义 |
| --- | --- |
| `audioMs`、`run`、`runs` | 文件时长（毫秒）、当前轮序号、总轮数 |
| `firstASRMs`、`firstTranslationMs` | 从文件开始到第一条识别、第一条非空译文发布，包含文件前导静音。草稿和正式行均计入 |
| `medianFirstTranslationMs` | 多次回放的首译时间中位数 |
| `turns`、`turnsWithTranslation` | 有识别结果的语音段数、其中观察到非空译文的段数。一段可对应多条正式行 |
| `turnASRP50Ms`、`turnAfterASRP50Ms` | 从语音起点到首条识别、从首条识别到首条非空译文的 P50。两项分别按段计算后取中位数，相加不一定等于整体 P50 |
| `turnFirstP50Ms`、`turnFirstP90Ms`、`turnFirstP95Ms`、`turnFirstMaxMs` | 从各段语音起点到首条非空译文发布（含草稿）的 P50、P90、P95 和最大值，仅统计有读数的段 |
| `turnsUnder2s`、`under2sRate`、`turnsOver3s` | 首译延迟小于 2000 ms 的段数、该段数占全部 `turns` 的比例、首译延迟超过 3000 ms 的段数 |
| `turnTimingsMs` | 仅加 `--include-turns` 时输出。每段依次记录文件内语音起点、首条识别延迟、首译延迟，单位为毫秒。缺失的首译记为 -1 |
| `rowFirstTokenP50Ms`、`rowFirstTokenMaxMs` | 每条保留的正式行从创建到首个非空译文的等待，包含排队。单次回放内按最近秩取 P50，另报最大值 |
| `rows`、`shortRows`、`revoked` | 保留的正式行、其中不超过 2 个英文词的行、曾经撤回的行。短答也会计入短行，不能仅按短行数判错 |
| `revokedWithTranslation`、`revokedRate`、`shortRate` | 撤回时已有译文的行数、撤回率 `revoked / (rows + revoked)`、短行率 `shortRows / rows` |
| `insideCuts`、`boundaries`、`insideCutRate` | 同段相邻正式行中前一行没有句末标点的次数、同段相邻行边界总数、两者之比。标点可能缺失，需结合固定参考断句判断 |
| `referenceCuts`、`referenceBoundaries`、`referenceCutRate` | 落在参考句内部的切断数、整段音频中可对齐的字幕行间边界数、两者之比。检查范围包括跨语音段的行间边界 |
| `matchedWords`、`referenceWords`、`referenceCoverage` | 成功对齐的参考词数、参考总词数、两者之比 |
| `sourceEchoes`、`sourceEchoRate` | 最终译文被判为长英文原文回显的行数、占保留行的比例 |
| `termRows`、`termMismatches`、`termMismatchRate` | 识别到受检查术语的行数、其中发生明确冲突的行数、冲突行占术语行的比例。目前重点检查特定语境下 ACL/PCL 的方向 |
| `backlogEvents`、`memoryWarnings` | Qwen 音频进入积压的次数、回放期间收到的系统内存压力警告或严重事件次数。后者也受其他应用影响 |
| `rowsWithVisibleTranslation`、`incomplete`、`asrErrors` | 裁掉显示卡片前有译文的行、缺最终译文的行、识别错误数 |

真实回放的 XCTest 强制检查漏译、未提交尾句、识别错误、原文回显和术语冲突。可选预算中，`--max-first-ms` 检查多轮首译中位数，其余逐轮检查，任一轮超限即失败。若要求每一段都在 3 秒内出现译文，使用 `--max-turns-over-3s 0`。它和 `--max-turn-p95-ms` 都要求每一段有首译读数。`--max-short-rate` 可以限制短行率。所有比例均取 0 到 1，分母为零时输出 `null`。此时普通比例上限跳过检查，参考切断率上限按前述规则判失败。

普通 CI 只强制执行离线检查。音频回放没有测量声卡采集或窗口绘制。回显和术语规则只覆盖可识别的错误，仍需人工复查语义和专业术语。

原有的 `python3 benchmark/run_benchmark.py --models qwen3.5:4b-mlx` 仍用于比较固定文本上的翻译模型。其计时从发送文本请求开始，不能直接当作同传首译时间。
