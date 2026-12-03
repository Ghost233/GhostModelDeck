# Ghost Model Deck {{VERSION}}

发布标签为 `{{TAG}}`。参见[发布版本号规则](https://github.com/Ghost233/GhostModelDeck/blob/{{TAG}}/docs/release-versioning.md)。

## 本次变更

<!-- 每次发布前人工更新本节；workflow 不自动推导变更内容。 -->

- 运行监控新增每个实例的内存明细，可查看引擎上报的用量、预算和相关启动参数，辅助调整内存配置。
- Splash 展示 Metal、KV、专家、PLE 和视觉缓存等可用分项；oMLX 展示进程、热缓存及模型估算；llama.cpp 展示启动日志中的缓冲分配。
- 区分实时值、内存预算、启动分配和估算。缺失的引擎数据不会显示为零，各项可能重叠。

## 资产

- `GhostModelDeck-{{VERSION}}.dmg`：macOS 安装镜像（Apple Silicon，未签名、未公证；安装说明见 DMG 内 README.txt）。
- `manifest.json`：版本与 DMG 的 sha256、大小清单（供检查更新功能使用）。
- `SHA256SUMS`：DMG 与 manifest.json 的 sha256 校验和，可用 `shasum -a 256 -c SHA256SUMS` 核对。
