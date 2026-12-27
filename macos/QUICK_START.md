# 在 Mac 上用 LCT 看第一段双语字幕

本指南适用于带 Ollama 翻译功能的 macOS 直装版。第一次建议播放一小段有权使用的英文讲座，确认字幕、翻译和停止采集都正常，再用于会议。

## 安装前

- 需要 macOS 15 或更新版本。建议使用 Apple 芯片的 Mac。想同时识别系统声音和麦克风，建议使用 macOS 26 或更新版本和支持双路识别的引擎。
- 准备可用的 Ollama 服务和翻译模型。本机安装时，模型需要下载一次。默认配置中的 `qwen3.5:4b-mlx` 约为 3.97 GB，向导会根据机器推荐模型。识别语言资源可能也需要下载。
- 要看视频或听远端发言，开启系统音频。只有需要识别自己说话时才开启麦克风。按系统提示确认相关权限。

## 从哪里下载

先看 [LCT 发布页](https://github.com/PCcoding666/LCT/releases)。找到明确标注 macOS 的版本，下载其附件中的 `.dmg` 文件并将其中的 LCTMac 应用拖入“应用程序”。

**如果只看到 Windows 的 .exe 或源码包，说明该条发布没有 Mac 安装包。** 可以检查其他发布条目。没有可用 DMG 时，请等待 Mac 版发布。能自行构建的开发者可按 [开发指南](README.md) 操作。

## 首次打开

1. 在欢迎向导中查看 **Microphone**、**Speech Recognition** 和 **System Audio**。只听电脑里的声音时，确认系统音频授权。部分配置还会请求“屏幕与系统音频录制”权限。
2. 如果看到 **Ollama Required**，点 **Download Ollama**，完成[本机安装](https://ollama.com/download/mac)并打开 Ollama，回到 LCT 点 **Check Again**。
3. 选择已安装的模型，或根据向导下载一个推荐模型。**Skip for Now** 只能跳过设置。当前版本在点 Start 时仍会检查 Ollama 服务和模型。
4. 进入设置（⌘,），按下表选择音源和语言，然后保存。

| 在哪里 | 选什么 |
|---|---|
| Audio Capture | 开启 Capture System Audio，关闭 Capture Microphone |
| Speech Recognition → Engine | 先保留 Apple。可选的 Qwen3-ASR 负责识别语音，翻译另需 Ollama |
| Language → System Audio Language | English (US) 或与材料相符的语言 |
| Language → Target Language | Chinese |

## 试一次

点击 **Start** 并播放一段有人声的英语内容。听到声音后，检查原文和中文译文是否出现。按 ⌘O 切换悬浮窗，拖动到合适位置。结束后点击 **Stop**，确认字幕不再更新。

- **听讲座**时想留下原文和译文，可在下一次开始前选择 File → Export as Markdown（⌘E），或导出文本、SRT。SRT 时间是估算值。
- **开客户会**前请先确认有权处理会议声音。只听远端时保持麦克风关闭。数字、日期和承诺条件请结合原句向对方确认。
- **本地历史默认关闭**。想跨会话保留字幕，可在 Advanced → History 开启 Keep Translation History。关闭后停止新增记录，旧记录仍保留。
- 需要本地处理时，使用本机 Ollama 和本地模型，保持 Allow Remote Ollama 关闭。选择远端服务会把待翻译文本及适用的上下文发给该服务。

## 卡在哪一步？

| 现象 | 先试这一步 |
|---|---|
| 点 Start 后回到待机 | 查看主窗口提示。确认 Ollama 已运行，Translation Model 选中了已安装的模型 |
| 电脑在放视频，字幕不动 | 确认已开启系统音频、视频有语音，并在系统设置的“隐私与安全性”中检查对应权限 |
| 语言旁出现警告 | 检查所选语言是否有可用的本机语音资源，按提示安装或改用可用语言 |
| 有原文，没译文 | 检查目标语言、Ollama 连接和模型加载状态。需要时在 Translation Model 刷新模型列表 |
| 不见悬浮窗 | 在 LCT 中按 ⌘O。还可以用 ⌘P 暂停或继续，用 ⇧⌘C 复制翻译 |

仍无法解决时，可在 [GitHub Issues](https://github.com/PCcoding666/LCT/issues) 说明 macOS 版本、芯片、内存、音源、识别引擎、翻译模型和已去除敏感内容的错误提示。不要公开客户录音、字幕、密钥或未经检查的日志。
