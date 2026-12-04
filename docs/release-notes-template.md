# Ghost Model Deck {{VERSION}}

发布标签为 `{{TAG}}`。参见[发布版本号规则](https://github.com/Ghost233/GhostModelDeck/blob/{{TAG}}/docs/release-versioning.md)。

## 本次变更

<!-- 每次发布前人工更新本节；workflow 不自动推导变更内容。 -->

- 引擎管理提供官方 llama.cpp Git 主线入口。未指定引擎且模型没有保存偏好时，新建 GGUF 实例优先使用已安装的官方主线。
- oMLX 受管更新在新版安装并登记成功后清理被替换的旧版。仍被使用或关联、或者无法安全确认的旧版会保留并提示。
- llama.cpp 从 Git 构建成功并通过运行依赖检查后，清理 GMD 为本次任务创建的源码克隆，保留可运行的二进制、动态库、提交记录和构建日志。

## 资产

- `GhostModelDeck-{{VERSION}}.dmg`：macOS 安装镜像（Apple Silicon，未签名、未公证；安装说明见 DMG 内 README.txt）。
- `manifest.json`：版本与 DMG 的 sha256、大小清单（供检查更新功能使用）。
- `SHA256SUMS`：DMG 与 manifest.json 的 sha256 校验和，可用 `shasum -a 256 -c SHA256SUMS` 核对。
