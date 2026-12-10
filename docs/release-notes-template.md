# Ghost Model Deck {{VERSION}}

发布标签为 `{{TAG}}`。参见[发布版本号规则](https://github.com/Ghost233/GhostModelDeck/blob/{{TAG}}/docs/release-versioning.md)。

## 本次变更

<!-- 每次发布前人工更新本节；workflow 不自动推导变更内容。 -->

- 同步 Splash 1.8.0 启动参数，新增 PLE 系统文件缓存，与 Qwen4-35B-A3B 的 NVFP4 KV 缓存格式。
- 启动时依据引擎帮助判断支持情况，保留旧引擎使用的配置。更新思考预算与结束文字说明。
- 运行监控显示 Splash 报告的实际 KV 缓存格式。

## 资产

- `GhostModelDeck-{{VERSION}}.dmg`：macOS 安装镜像（Apple Silicon，未签名、未公证；安装说明见 DMG 内 README.txt）。
- `manifest.json`：版本与 DMG 的 sha256、大小清单（供检查更新功能使用）。
- `SHA256SUMS`：DMG 与 manifest.json 的 sha256 校验和，可用 `shasum -a 256 -c SHA256SUMS` 核对。
