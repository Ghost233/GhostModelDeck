# Ghost Model Deck {{VERSION}}

发布标签为 `{{TAG}}`。参见[发布版本号规则](https://github.com/Ghost233/GhostModelDeck/blob/{{TAG}}/docs/release-versioning.md)。

## 本次变更

<!-- 每次发布前人工更新本节；workflow 不自动推导变更内容。 -->

- Splash 启动配置新增「严格思考」，可在思考尚未闭合时避免因停止 token 提前结束输出。
- 补齐 SSD 历史缓存间隔、Qwen4 循环适配器、服务启动采样默认值、推理并发槽位、停止服务等待时长及 Neural Engine 重新校准的中文控件。
- 按当前 Splash 帮助显示可用的激活精度。切换到旧引擎时保留保存值，启动时省略未经当前帮助确认支持的新增选项。

## 资产

- `GhostModelDeck-{{VERSION}}.dmg`：macOS 安装镜像（Apple Silicon，未签名、未公证；安装说明见 DMG 内 README.txt）。
- `manifest.json`：版本与 DMG 的 sha256、大小清单（供检查更新功能使用）。
- `SHA256SUMS`：DMG 与 manifest.json 的 sha256 校验和，可用 `shasum -a 256 -c SHA256SUMS` 核对。
