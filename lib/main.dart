import 'package:flutter/material.dart';

import 'app/app_shell_controller.dart';
import 'ui/app_theme.dart';
import 'ui/benchmark_page.dart';
import 'ui/council_page.dart';
import 'ui/desktop_home_route.dart';
import 'ui/download_tasks_page.dart';
import 'ui/embedding_page.dart';
import 'ui/engine_page.dart';
import 'ui/engine_runtime_switch.dart';
import 'ui/instances_page.dart';
import 'ui/jev_playground_page.dart';
import 'ui/library_page.dart';
import 'ui/llm_playground_page.dart';
import 'ui/mcp_page.dart';
import 'ui/model_connections_page.dart';
import 'ui/model_routers_page.dart';
import 'ui/model_search_page.dart';
import 'ui/runtime_monitor_page.dart';
import 'ui/settings_page.dart';

void main() => runApp(const GhostModelDeckApp());

class GhostModelDeckApp extends StatelessWidget {
  const GhostModelDeckApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Ghost Model Deck',
    debugShowCheckedModeBanner: false,
    theme: buildJevTheme(Brightness.light),
    darkTheme: buildJevTheme(Brightness.dark),
    onGenerateRoute: (settings) => DesktopHomeRoute(
      settings: settings,
      builder: (_) => const _ManagerShell(),
    ),
  );
}

class _ManagerShell extends StatefulWidget {
  const _ManagerShell();
  @override
  State<_ManagerShell> createState() => _ManagerShellState();
}

class _ManagerShellState extends State<_ManagerShell>
    with TickerProviderStateMixin {
  late final AppShellController _controller;
  late final TabController _workspaceTabs;
  late final TabController _capabilityTabs;

  @override
  void initState() {
    super.initState();
    _controller = AppShellController()..addListener(_syncTabs);
    _workspaceTabs = TabController(length: 2, vsync: this);
    _capabilityTabs = TabController(length: 3, vsync: this);
    _controller.start();
  }

  void _syncTabs() {
    if (_workspaceTabs.index != _controller.workspaceTabIndex) {
      _workspaceTabs.index = _controller.workspaceTabIndex;
    }
    if (_capabilityTabs.index != _controller.capabilityTabIndex) {
      _capabilityTabs.index = _controller.capabilityTabIndex;
    }
  }

  @override
  void dispose() {
    _controller
      ..removeListener(_syncTabs)
      ..dispose();
    _capabilityTabs.dispose();
    _workspaceTabs.dispose();
    super.dispose();
  }

  Widget _navigation(String label, IconData icon, AppPage target) {
    final scheme = Theme.of(context).colorScheme;
    final selected = _controller.page == target;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
      child: Material(
        color: selected
            ? scheme.onSurface.withValues(alpha: .06)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(8),
        child: ListTile(
          selected: selected,
          dense: true,
          minTileHeight: 42,
          contentPadding: const EdgeInsets.symmetric(horizontal: 12),
          horizontalTitleGap: 11,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
          leading: Icon(
            icon,
            size: 18,
            color: selected ? scheme.onSurface : scheme.onSurfaceVariant,
          ),
          title: Text(
            label,
            style: Theme.of(context).textTheme.bodyMedium?.copyWith(
              fontWeight: selected ? FontWeight.w600 : FontWeight.w400,
              color: selected ? scheme.onSurface : scheme.onSurfaceVariant,
            ),
          ),
          onTap: () => _controller.navigate(target),
        ),
      ),
    );
  }

  Widget _groupLabel(String label) => Padding(
    padding: const EdgeInsets.fromLTRB(24, 22, 12, 8),
    child: Align(
      alignment: Alignment.centerLeft,
      child: Text(label, style: Theme.of(context).textTheme.labelSmall),
    ),
  );

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _controller,
      builder: (context, _) {
        final path = _controller.libraryPath;
        final scheme = Theme.of(context).colorScheme;
        if (path == null) {
          return Scaffold(
            body: Center(
              child: _controller.settingsError == null
                  ? const CircularProgressIndicator(strokeWidth: 2)
                  : Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(_controller.settingsError!),
                        const SizedBox(height: 12),
                        TextButton(
                          onPressed: _controller.loadSettings,
                          child: const Text('重试'),
                        ),
                      ],
                    ),
            ),
          );
        }
        final page = _controller.page;
        return Scaffold(
          body: SafeArea(
            child: Column(
              children: [
                if (_controller.settingsError != null)
                  MaterialBanner(
                    key: const Key('settings-error-banner'),
                    backgroundColor: scheme.errorContainer,
                    leading: Icon(Icons.error_outline, color: scheme.error),
                    content: Text(_controller.settingsError!),
                    actions: [
                      TextButton(
                        onPressed: _controller.clearSettingsError,
                        child: const Text('关闭'),
                      ),
                    ],
                  ),
                TabBar(
                  key: const Key('workspace-tabs'),
                  controller: _workspaceTabs,
                  onTap: _controller.selectWorkspace,
                  tabs: const [
                    Tab(text: '引擎'),
                    Tab(text: '测试场'),
                  ],
                ),
                if (_controller.workspaceTabIndex == 1)
                  TabBar.secondary(
                    key: const Key('playground-capability-tabs'),
                    controller: _capabilityTabs,
                    onTap: _controller.selectCapability,
                    tabs: const [
                      Tab(text: '通用 LLM'),
                      Tab(text: 'JEV'),
                      Tab(text: '嵌入'),
                    ],
                  ),
                Expanded(
                  child: Row(
                    children: [
                      Container(
                        width: 188,
                        color: scheme.surfaceContainerLow,
                        child: Column(
                          children: [
                            Padding(
                              padding: const EdgeInsets.fromLTRB(
                                24,
                                26,
                                12,
                                12,
                              ),
                              child: Row(
                                children: [
                                  Container(
                                    width: 28,
                                    height: 28,
                                    decoration: BoxDecoration(
                                      color: scheme.primary,
                                      borderRadius: BorderRadius.circular(8),
                                    ),
                                    child: Icon(
                                      Icons.hub_outlined,
                                      color: scheme.onPrimary,
                                      size: 17,
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Expanded(
                                    child: Tooltip(
                                      message: 'Ghost Model Deck',
                                      child: Text(
                                        'Ghost Model Deck',
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis,
                                        style: Theme.of(context)
                                            .textTheme
                                            .titleMedium,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Expanded(
                              child: ListView(
                                padding: EdgeInsets.zero,
                                children: [
                                  if (_controller.workspaceTabIndex == 0) ...[
                                    EngineRuntimeSwitch(
                                      catalog: _controller.engines,
                                    ),
                                    _groupLabel('模型'),
                                    _navigation(
                                      '发现模型',
                                      Icons.search_rounded,
                                      AppPage.modelSearch,
                                    ),
                                    _navigation(
                                      '模型库',
                                      Icons.folder_outlined,
                                      AppPage.library,
                                    ),
                                    _navigation(
                                      '下载',
                                      Icons.download_outlined,
                                      AppPage.downloadTasks,
                                    ),
                                    _groupLabel('服务'),
                                    _navigation(
                                      '引擎管理',
                                      Icons.memory_outlined,
                                      AppPage.engines,
                                    ),
                                    _navigation(
                                      '实例',
                                      Icons.layers_outlined,
                                      AppPage.instances,
                                    ),
                                    _navigation(
                                      '模型连接',
                                      Icons.link_rounded,
                                      AppPage.modelConnections,
                                    ),
                                    _navigation(
                                      '运行监控',
                                      Icons.monitor_heart_outlined,
                                      AppPage.runtimeMonitor,
                                    ),
                                    _navigation(
                                      '委员会配置',
                                      Icons.groups_outlined,
                                      AppPage.council,
                                    ),
                                    _navigation(
                                      '模型路由',
                                      Icons.alt_route_outlined,
                                      AppPage.modelRouters,
                                    ),
                                    _navigation(
                                      'MCP',
                                      Icons.cable_outlined,
                                      AppPage.mcp,
                                    ),
                                  ] else ...[
                                    _groupLabel('测试'),
                                    _navigation(
                                      '基础测试',
                                      Icons.science_outlined,
                                      switch (_controller.capabilityTabIndex) {
                                        0 => AppPage.llmPlayground,
                                        1 => AppPage.jevPlayground,
                                        _ => AppPage.embedding,
                                      },
                                    ),
                                    if (_controller.capabilityTabIndex == 1)
                                      _navigation(
                                        '基准评测',
                                        Icons.assessment_outlined,
                                        AppPage.benchmark,
                                      ),
                                  ],
                                ],
                              ),
                            ),
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 20,
                                vertical: 10,
                              ),
                              child: Divider(color: scheme.outlineVariant),
                            ),
                            _navigation(
                              '设置',
                              Icons.tune_rounded,
                              AppPage.settings,
                            ),
                            const SizedBox(height: 18),
                          ],
                        ),
                      ),
                      VerticalDivider(width: 1, color: scheme.outlineVariant),
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(32, 30, 32, 28),
                          child: IndexedStack(
                            index: page.index,
                            children: [
                              ModelSearchPage(
                                browser: _controller.browser,
                                downloads: _controller.downloads,
                                libraryPath: path,
                                onDownloadStarted: () =>
                                    _controller.navigate(AppPage.downloadTasks),
                              ),
                              if (_controller.isPageOpened(
                                AppPage.downloadTasks,
                              ))
                                DownloadTasksPage(
                                  downloads: _controller.downloads,
                                  engines: _controller.engines,
                                )
                              else
                                const SizedBox.shrink(),
                              if (_controller.isPageOpened(AppPage.library))
                                LibraryPage(
                                  library: _controller.library,
                                  libraryPath: path,
                                  libraryPaths: _controller.libraryPaths,
                                  engines: _controller.engines,
                                  publicRoutes: _controller.publicRoutes,
                                  publicGateway: _controller.publicGateway,
                                  onCreateInstance:
                                      _controller.openCreateInstance,
                                )
                              else
                                const SizedBox.shrink(),
                              if (_controller.isPageOpened(AppPage.engines))
                                EnginePage(
                                  catalog: _controller.engines,
                                  pickEngineDirectory:
                                      _controller.pickEngineDirectory,
                                  onDownloadStarted: () => _controller.navigate(
                                    AppPage.downloadTasks,
                                  ),
                                )
                              else
                                const SizedBox.shrink(),
                              if (_controller.isPageOpened(AppPage.settings))
                                SettingsPage(
                                  preferences: _controller.preferences,
                                  startupSet: _controller.startupSet,
                                  instances: _controller.instances,
                                  libraryPath: path,
                                  onLibraryPathChanged:
                                      _controller.saveDirectory,
                                  libraryPaths: _controller.libraryPaths,
                                  onLibraryPathsChanged:
                                      _controller.saveLibraryPaths,
                                  pickLibraryDirectory:
                                      _controller.pickLibraryDirectory,
                                  softwareUpdate: _controller
                                      .softwareUpdateConfig(),
                                )
                              else
                                const SizedBox.shrink(),
                              if (_controller.isPageOpened(AppPage.council))
                                CouncilPage(
                                  controller: _controller.council,
                                  onOpenLibrary: () =>
                                      _controller.navigate(AppPage.library),
                                )
                              else
                                const SizedBox.shrink(),
                              if (_controller.isPageOpened(AppPage.mcp))
                                McpPage(server: _controller.mcp)
                              else
                                const SizedBox.shrink(),
                              if (_controller.isPageOpened(
                                AppPage.jevPlayground,
                              ))
                                JevPlaygroundPage(
                                  gateway: _controller.publicGateway,
                                  mcp: _controller.mcp,
                                  active:
                                      _controller.workspaceTabIndex == 1 &&
                                      page == AppPage.jevPlayground,
                                )
                              else
                                const SizedBox.shrink(),
                              if (_controller.isPageOpened(
                                AppPage.llmPlayground,
                              ))
                                LlmPlaygroundPage(
                                  gateway: _controller.publicGateway,
                                  active:
                                      _controller.workspaceTabIndex == 1 &&
                                      page == AppPage.llmPlayground,
                                )
                              else
                                const SizedBox.shrink(),
                              if (_controller.isPageOpened(AppPage.benchmark))
                                BenchmarkPage(
                                  resources: _controller.benchmarkResources,
                                  runner: _controller.benchmarks,
                                  gameWork: _controller.benchmarkGameWork,
                                )
                              else
                                const SizedBox.shrink(),
                              if (_controller.isPageOpened(AppPage.embedding))
                                EmbeddingPage(
                                  gateway: _controller.publicGateway,
                                  active:
                                      _controller.workspaceTabIndex == 1 &&
                                      page == AppPage.embedding,
                                )
                              else
                                const SizedBox.shrink(),
                              if (_controller.isPageOpened(AppPage.instances))
                                InstancesPage(
                                  instances: _controller.instances,
                                  models: _controller.council.models,
                                  startupSet: _controller.startupSet,
                                  initialArtifactId:
                                      _controller.instanceArtifact,
                                  onInitialArtifactHandled:
                                      _controller.clearInitialArtifact,
                                  prepare: _controller.prepareInstanceResources,
                                )
                              else
                                const SizedBox.shrink(),
                              if (_controller.isPageOpened(
                                AppPage.runtimeMonitor,
                              ))
                                RuntimeMonitorPage(
                                  instances: _controller.instances,
                                  active:
                                      _controller.workspaceTabIndex == 0 &&
                                      page == AppPage.runtimeMonitor,
                                )
                              else
                                const SizedBox.shrink(),
                              if (_controller.isPageOpened(
                                AppPage.modelConnections,
                              ))
                                ModelConnectionsPage(
                                  instances: _controller.instances,
                                  gateway: _controller.publicGateway,
                                  mcp: _controller.mcp,
                                )
                              else
                                const SizedBox.shrink(),
                              if (_controller.isPageOpened(
                                AppPage.modelRouters,
                              ))
                                ModelRoutersPage(
                                  routers: _controller.modelRouters,
                                  gateway: _controller.publicGateway,
                                )
                              else
                                const SizedBox.shrink(),
                            ],
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
