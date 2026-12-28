# Ghost Model Deck {{VERSION}}

发布标签为 `{{TAG}}`。参见[发布版本号规则](https://github.com/Ghost233/GhostModelDeck/blob/{{TAG}}/docs/release-versioning.md)。

## 本次变更

<!-- 每次发布前人工更新本节；workflow 不自动推导变更内容。 -->

- 修复 Splash 设置页首次打开时要求先测试运行的问题。选择本地模型和配套草稿后，直接读取文件结构和设备信息，无需启动推理服务或读取历史采样。
- 修改上下文、并发数、内存预算或 KV 格式时，右栏重新计算满载文本内存，展开可查看字节明细和公式。窄窗口可从「内存估算与状态」查看。
- 静态规划器按 GhostSplash 10.0.3 规则构建，适用于支持该引擎的 Apple Silicon Mac（macOS 26.4 及以上）。规划值不含动态 ANE 校准、图片处理峰值及可选缓存。

## 资产

- `GhostModelDeck-{{VERSION}}.dmg`：macOS 安装镜像（Apple Silicon，未签名、未公证；安装说明见 DMG 内 README.txt）。
- `manifest.json`：版本与 DMG 的 sha256、大小清单（供检查更新功能使用）。
- `SHA256SUMS`：DMG 与 manifest.json 的 sha256 校验和，可用 `shasum -a 256 -c SHA256SUMS` 核对。
