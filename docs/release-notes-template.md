# Ghost Model Deck {{VERSION}}

发布标签为 `{{TAG}}`。参见[发布版本号规则](https://github.com/Ghost233/GhostModelDeck/blob/{{TAG}}/docs/release-versioning.md)。

## 本次变更

<!-- 每次发布前人工更新本节；workflow 不自动推导变更内容。 -->

- 适配 GhostSplash 1.8.2：移除已下线的 `--compact-draft-{head,capacity,ranking}` 参数、准备期 `SPLCHD02` 校验及 `compact` 状态展示；`--kv-format` 收敛为 `int8`/`bf16`/`nvfp4`/`q4h`，`--state-format` 移除 `q4h`，`--activations` 移除 `q4h`。已保存的旧配置予以保留并在启动时自动省略失效项。
- 移除测试场工作区、基准评测模块与 5 个评测 submodule，并清理残留评测锁、未使用的调试投影及 `libbigdata`/`libcompress` 依赖。
- 合并 #137–#151 稳定性与架构优化：加固应用退出、oMLX/Splash/llama.cpp 生命周期、Prefill 租约、原子 JSON 存储、网关流式/MCP、运行监控、模型库 isolate 扫描下载、更新器及发布脚本；抽离共享进程与 HTTP/SSE 基础设施、收紧界面边界、按领域整理 `lib/` 目录并启用异步与资源释放 lint。

## 资产

- `GhostModelDeck-{{VERSION}}.dmg`：macOS 安装镜像（Apple Silicon，未签名、未公证；安装说明见 DMG 内 README.txt）。
- `manifest.json`：版本与 DMG 的 sha256、大小清单（供检查更新功能使用）。
- `SHA256SUMS`：DMG 与 manifest.json 的 sha256 校验和，可用 `shasum -a 256 -c SHA256SUMS` 核对。
