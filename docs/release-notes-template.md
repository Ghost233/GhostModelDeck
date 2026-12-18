# Ghost Model Deck {{VERSION}}

发布标签为 `{{TAG}}`。参见[发布版本号规则](https://github.com/Ghost233/GhostModelDeck/blob/{{TAG}}/docs/release-versioning.md)。

## 本次变更

<!-- 每次发布前人工更新本节；workflow 不自动推导变更内容。 -->

- 同步 GhostSplash 1.8.2 后续 CLI 清理：将已移除的 `--prompt-lookup`、`--prompt-lookup-min-match`、`--fast-topk` 纳入退役列表，从参数界面隐藏并移除对应辅助提示；已保存的旧配置予以保留并在启动时自动省略，避免触发退出码 2（保留 `--verify-rows` 及「推测与采样优化」分组）。
- 补齐 Splash `--gpu-share`（GPU 占空比，整数 50–100，默认 100）启动参数，纳入引擎帮助支持校验：仅当当前 Splash 帮助声明支持时在界面启用并传入启动命令，旧引擎保留已保存值并在启动时省略。

## 资产

- `GhostModelDeck-{{VERSION}}.dmg`：macOS 安装镜像（Apple Silicon，未签名、未公证；安装说明见 DMG 内 README.txt）。
- `manifest.json`：版本与 DMG 的 sha256、大小清单（供检查更新功能使用）。
- `SHA256SUMS`：DMG 与 manifest.json 的 sha256 校验和，可用 `shasum -a 256 -c SHA256SUMS` 核对。
