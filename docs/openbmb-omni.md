# 在 GMD 中调用 OpenBMB 全双工服务

在引擎管理中从 `https://github.com/OpenBMB/llama.cpp-omni` 的 `main` 分支构建 `llama-omni-server`。为主 GGUF 新建实例。MiniCPM-o 5.5 的音频、视觉、语音合成和声码器权重分别放在主文件旁的 `audio/`、`vision/`、`tts/`、`token2wav-gguf/` 中。启动前确认下载已经完成。

## 分项安装与更新

源码构建前可点「检查编译工具」。推荐用 Homebrew 安装可选的编译缓存工具（`brew install ccache`）。安装、重试和重新构建都会自动检测，无需从终端启动 GMD。未检测到可用的 ccache 时仍可直接编译。

在「引擎管理 → llama.cpp-omni · 官方主线」中分别管理引擎、视觉编码器和音频编码器。未安装时点「安装」从官方主线构建，已登记后点「管理组件」。可单独下载缺少的组件，也可一次构建并补齐。各任务在下载页独立显示进度，某一项失败时可只重试该项。引擎用「从 Git 重新构建」更新，编码器可分别检查更新。

编码器来自 [OpenBMB 官方仓库](https://huggingface.co/openbmb/MiniCPM-o-5_5-gguf/tree/main)，按固定提交下载并核对文件大小和 SHA-256。每个组件单独保存当前版本，更新验证成功后才切换。旧版本保留供正在运行的实例使用。启动时优先使用已验证的引擎组件，缺失时检查模型旁的配套目录。运行目录中的临时链接随实例清理，不改动模型目录。

## 加载 LCO 并使用视觉全双工

同一份 `llama-omni-server` 可以加载不同的兼容 GGUF。每个实例分别设置权重加载与交互。

- 在「权重加载」中选择「自动识别模型」。GMD 读取 GGUF 的 `les.moe.layout`，检测到布局时启用 LES。也可手选按需加载或常规内存映射，手选 LES 要求模型有对应布局。
- 在「全双工与 WS 会话」中选择媒体类型 2，开启全双工，关闭 TTS。新实例默认采用这一组合。此时主文件旁需要 `audio/` 和 `vision/` 下的编码器，无需语音合成和声码器文件。
- 新建实例默认使用 131072 上下文、Q4_0 K/V 缓存、Flash Attention、256 个共享槽位和每层 48 个解码驻留槽。已保存的显式参数继续生效。
- 在 Apple Silicon 上，默认关闭 5 GB 目标保护，LES 使用 8 个读取线程、深度 8 的预测预取、跨帧复用和系统文件缓存。配置参考 [OpenBMB 部署说明](https://github.com/OpenBMB/llama.cpp-omni/blob/de250a94fbeb31711891e702b12963002bf676a7/docs/SKILL_cn.md#L69-L90)，上下文和缓存精度采用本机实测组合。若启用低内存保护，建议同时将驻留窗口改为 8。
- 开启 5 GB 目标保护后，GMD 关闭 LES 额外预读，每 20 毫秒采样本实例的驻留内存和物理占用。任一达到 4 GB 或无法读取时提前停止。该保护无法保证瞬时峰值低于 5 GB。KV 缓存留在统一内存中，当前引擎没有运行时 SSD 分页开关。

## 连接实例

启动后等模型初始化成功，从运行监控复制当前实例的 **WS 转发地址**。每次启动端口可能改变。使用本机原生 WebSocket 客户端连接 `ws://127.0.0.1:<端口>/backend`，一个实例同时接受一个会话。该接口采用 OpenBMB 原生协议，普通 OpenAI 文本客户端无法直接调用。

第一条消息使用 `session.init`。下例开启全双工、关闭语音输出并请求听说概率。

```json
{"type":"session.init","payload":{"mode":"full_duplex","use_tts":false,"fc_duplex":false,"config":{"ls_decision_mode":"binary","ls_log_prob":true,"speak_threshold":0.5}}}
```

也可只发 `{"type":"session.init","payload":{}}` 采用实例配置。客户端显式指定的字段优先。收到 `session.created` 后，持续发送 `input.append`，同时读取服务端事件。以下占位符需要替换成真实的 Base64 数据。

```json
{"type":"input.append","input":{"input_id":"frame-1","sample_rate":16000,"audio_base64":"<单声道 float32 PCM>","video_frames":["<一帧 JPEG>"]}}
```

在上游 `de250a9` 的普通全双工模式下，每帧都需要 16 kHz 单声道 float32 PCM 音频，直接编码原始采样字节，不带 WAV 头。图像可省略，有图像时引擎读取第一帧。关闭 TTS 仍需发送音频，缺失时会收到 `missing_audio`。

读取 `response.output.delta` 的 `kind` 区分 `listen`、`text`、`audio`。`response.done` 表示一次回答完成。退出发送 `{"type":"session.close"}` 后关闭连接。收到 `session.closed` 时查看 `reason`。

## 监控数据来源

- `/health` 仅确认进程可访问。GMD 还会检查 `omni_init` 的 `success`。
- `/live` 显示活跃会话和卡顿。HTTP 503 携带的卡顿信息仍有诊断价值。
- 监控按帧号合并 WebSocket 完成事件、引擎逐帧日志和运行时帧表。输入和解码累计值来自已完成的预填充和解码日志，包含控制 Token。末帧速度按各阶段 Token 数除以对应耗时计算。
- 会话断开后，运行中的实例保留最近 64 帧统计和本次累计值。新会话重新计数。
