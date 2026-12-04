# oMLX 更新后清理旧版本验证（2026-12-04）

受测源码基于 HEAD `3899fbc825706698f92da25325c540c6facc2763`，包含此前尚未提交的默认 Git 主线改动及本次受管 oMLX 清理。受测文件 SHA-256：

- `lib/omlx_engine.dart`: `b1f0c204773311de06b3292d037b65a5d7e4948c7732528a8744737222210007`
- `lib/engine_catalog.dart`: `752b4bbfe960822bc3b79f282fe58f46cd0955539aa5b6d4efc9d20e98281eea`
- `test/omlx_engine_test.dart`: `03ceca5ad31ca3659a1b1515bde47fb88200b9c3b1246defaaff0c4db544f362`

macOS arm64；隔离 Flutter 3.47.6（`5fc346839b5d0eef006ed8404392afb4dfae428d`）、Dart 3.13.5。项目真实 Noto CJK 字体 SHA-256 `b76b0433203017ca80401b2ee0dd69350349871c4b19d504c34dbdd80541690a`。

- oMLX 更新事务与旧版清理 17 项通过：先登记新版再清理、安装及登记失败保留、清理失败不回滚新版、Finder `.DS_Store`、旧版修改、额外文件、关联路径及活动文件检查。测试以临时目录和进程替身为边界，没有加载模型。
- 现有受管引擎目录测试 6 项、oMLX 原有安装及删除测试 3 项通过。`dart analyze`、`dart format`、`git diff --check` 均通过。测试输出位于 `/private/tmp/gmd-omlx-clean-dzSMiX/`。
- macOS 发行构建退出 0，主程序、App.framework 与 FlutterMacOS.framework 均核验为 arm64；构建前后业务源码差异一致。未替换运行中的 GMD。
- 以临时目录在 macOS 实测 `lsof`：未占用返回 1 且无输出，打开文件时输出进程行；清理守卫会保留被占用或结果不明确的旧版。
- 检查时用户的受管 oMLX 目录仅剩 `0.8.5rc2`，两个现有 GMD 模型仍可从公开模型列表看到。本次未对用户历史安装执行删除，也未发起实际 oMLX 新版本更新或真实模型推理。
