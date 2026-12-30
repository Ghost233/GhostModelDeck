# Ghost Model Deck {{VERSION}}

发布标签为 `{{TAG}}`。参见[发布版本号规则](https://github.com/Ghost233/GhostModelDeck/blob/{{TAG}}/docs/release-versioning.md)。

## 本次变更

<!-- 每次发布前人工更新本节；workflow 不自动推导变更内容。 -->

- 引擎管理新增 OpenBMB llama.cpp-omni 主线源码构建，支持为 MiniCPM-o 创建实例并通过本机 WebSocket 连接。请自行准备完整权重和配套文件，参见[连接说明](https://github.com/Ghost233/GhostModelDeck/blob/{{TAG}}/docs/openbmb-omni.md)。
- Omni 运行监控新增听说状态、说话概率、逐帧耗时、上下文和语音 Token 趋势。部分指标需要通过实例转发地址连接。完整模型的全双工推理尚未实测。
- llama.cpp、oMLX、Splash 和 GhostAneEmbed 采用紧凑指标卡。根据引擎上报的数据查看实时进度、请求、速度和内存趋势，点击图例可单独查看一项。

## 资产

- `GhostModelDeck-{{VERSION}}.dmg`：macOS 安装镜像（Apple Silicon，未签名、未公证；安装说明见 DMG 内 README.txt）。
- `manifest.json`：版本与 DMG 的 sha256、大小清单（供检查更新功能使用）。
- `SHA256SUMS`：DMG 与 manifest.json 的 sha256 校验和，可用 `shasum -a 256 -c SHA256SUMS` 核对。
