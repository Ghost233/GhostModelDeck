# Ghost Model Deck {{VERSION}}

发布标签为 `{{TAG}}`。参见[发布版本号规则](https://github.com/Ghost233/GhostModelDeck/blob/{{TAG}}/docs/release-versioning.md)。

## 本次变更

<!-- 每次发布前人工更新本节；workflow 不自动推导变更内容。 -->

- 修复普通聊天流在输出中文或 emoji 时提前中断的问题。
- Splash、llama.cpp 和 oMLX 的 `/v1/chat/completions` 转发引擎原始响应。流式与非流式都保留引擎给出的正文、思考、工具调用、用量、计时和 HTTP 错误。
- 公开模型名继续用于选择实例。响应中的 `model` 由所选引擎提供。

## 资产

- `GhostModelDeck-{{VERSION}}.dmg`：macOS 安装镜像（Apple Silicon，未签名、未公证；安装说明见 DMG 内 README.txt）。
- `manifest.json`：版本与 DMG 的 sha256、大小清单（供检查更新功能使用）。
- `SHA256SUMS`：DMG 与 manifest.json 的 sha256 校验和，可用 `shasum -a 256 -c SHA256SUMS` 核对。
