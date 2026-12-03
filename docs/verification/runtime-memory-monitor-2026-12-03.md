# 运行监控内存分项验证（2026-12-03）

范围：GMD 运行监控实例卡。各引擎按已上报数据展示，缺项不推算为零；实时、预算、启动分配和估算单独分组。数据来源为 Splash 状态接口、oMLX 管理状态和 llama.cpp 启动日志。

本机 Apple Silicon，Flutter 3.47.6，Dart 3.13.5。Noto Sans CJK Regular 字体 SHA-256 为 `b76b0433203017ca80401b2ee0dd69350349871c4b19d504c34dbdd80541690a`；按项目锁定字体和 MaterialIcons 运行 `flutter test --no-pub test/runtime_monitor_test.dart test/runtime_monitor_page_test.dart test/runtime_monitor_minute_test.dart`，28 项通过。相关 Dart 文件 format、analyze 与 `git diff --check` 均通过。

Widget 测试覆盖 900×560、浅色与深色、文字缩放 1.0 与 1.5、展开与折叠、零值和未知值。另以同一测试夹具导出 1040×820 的浅色展开截图 `/private/tmp/gmd-layout-noto.AbfJHDLX/gmd-memory-monitor.png`，人工检查了文字、值和引擎参数的可读性。截图为夹具数据，并非实时模型进程。

未在本次操作中启动真实推理模型或更新安装版 GMD。llama.cpp 的内存分项来自启动日志，仅当引擎实际输出对应行时显示；oMLX 部分值为引擎估算，界面明确标注。
