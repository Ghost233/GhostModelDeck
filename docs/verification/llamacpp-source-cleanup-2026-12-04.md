# llama.cpp 源码构建清理验证（2026-12-04）

受测 GMD 基于 HEAD `3899fbc825706698f92da25325c540c6facc2763`，包含同一工作区先前尚未提交的默认主线和 oMLX 改动。macOS arm64；隔离 Flutter 3.47.6（`5fc346839b5d0eef006ed8404392afb4dfae428d`）与 Dart 3.13.5。受测文件 SHA-256：

- `lib/engine_source_build.dart`: `c671cbdcc79860cfdf67d444a8a16621e5b6bd7069006e64216dfd6f500d8b79`
- `test/engine_source_build_test.dart`: `717a7fe0b50ee8b2c84f4a4e4501acbbcc02409ee08bd44113a2305a6845b59b`
- `test/engine_source_dialog_test.dart`: `1a71af448f49ae71f44dd63cda6258c257c0106adb6e102898d99c36f06b37a7`

`flutter test --no-pub --machine test/engine_source_build_test.dart test/engine_source_dialog_test.dart` 退出 0，40 项通过、无跳过，机器报告 `done.success=true`。覆盖源码克隆清理、原始本地仓库保留、重建、用户新增或修改文件、失败和取消、路径及链接变化、ARM64、Metal 动态库及有效嵌入符号；`dart analyze --fatal-infos`、`dart format --output=none --set-exit-if-changed` 与 `git diff --check` 均通过。输出、冒烟夹具及 `final-test-outcome.json` 位于 `/private/tmp/gmd-source-clean-tests-E9JkTP/`。

额外运行一次真实本地 Git + CMake 冒烟：临时仓库编译并清理克隆两次，二进制与实际 arm64 Metal 动态库保留；移除 Metal 构建产物后再次构建被拒绝，源码恢复保留。该临时 fixture 使用真实工具及从现有安装复制的动态库，不包含模型权重或推理调用。

当前已登记的官方主线构建 `59b716523f1ba73be12a9f0f51eb4c072b7fa523` 的 GMD 受管克隆，清理前约 718984 KiB。删除前核对登记和收据、完整 Git commit、源码无用户改动（仅 Finder `.DS_Store`）、二进制 SHA-256 与源码无打开文件；先在独立副本验证动态库解析和 Metal 设备识别。将源码暂移后，原二进制 `--version`、`--list-devices` 均退出 0，MTL0 可见且原两个公开模型仍在；随后删除该克隆，保留 build、收据和日志。未进行真实模型推理，也未替换运行中的 GMD。

固定 SDK 的 macOS 应用构建退出 0；主程序、App.framework、FlutterMacOS.framework 均为 arm64，构建前后 git diff 摘要一致。Home Repo 边界检查同时发现另一个 GCM 工作树有并发改动；只读核对为独立工作树，本次没有修改它。
