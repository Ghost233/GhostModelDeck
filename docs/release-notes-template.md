# Ghost Model Deck {{VERSION}}

发布标签为 `{{TAG}}`。参见[发布版本号规则](https://github.com/Ghost233/GhostModelDeck/blob/{{TAG}}/docs/release-versioning.md)。

## 本次变更

<!-- 每次发布前人工更新本节；workflow 不自动推导变更内容。 -->

- 本次更新统一本地发布工具和 GitHub Actions 的版本格式校验。次版本和补丁号各保留一位，按十进制连续进位，例如 `0.9.9 → 1.0.0`。
- 软件更新仍按标准 SemVer 比较版本。桌面端继续使用 Flutter。

## 资产

- `GhostModelDeck-{{VERSION}}.dmg`：macOS 安装镜像（Apple Silicon，未签名、未公证；安装说明见 DMG 内 README.txt）。
- `manifest.json`：版本与 DMG 的 sha256、大小清单（供检查更新功能使用）。
- `SHA256SUMS`：DMG 与 manifest.json 的 sha256 校验和，可用 `shasum -a 256 -c SHA256SUMS` 核对。
