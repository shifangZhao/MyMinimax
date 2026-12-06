import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'theme.dart';
import '../core/hooks/hook_pipeline.dart';
import '../core/tools/phone_tools.dart';
import '../core/api/llm_client.dart';
import '../core/api/time_offset_service.dart';
import '../core/tools/tool_registry.dart';
import '../core/skills/skill.dart';
import '../core/mcp/mcp_loader.dart';
import '../core/mcp/mcp_client.dart';
import '../core/mcp/mcp_registry.dart';
import '../core/skills/skill_loader.dart';
import '../core/saf/saf_client.dart';
import '../shared/utils/cache_cleaner.dart';
import '../core/hooks/hook_pipeline.dart';
// safety_hook.dart 已删除
import '../core/hooks/builtin/retry_decision_hook.dart';
import '../core/hooks/builtin/compaction_warning_hook.dart';
import '../core/hooks/builtin/pii_detect_hook.dart';
import '../core/i18n/i18n_provider.dart';
import '../features/chat/presentation/chat_page.dart';
import '../features/settings/presentation/settings_page.dart';
import '../features/map/presentation/map_page.dart';
import '../features/settings/data/settings_repository.dart';
import '../core/tools/amap_tools.dart' show AmapTools;
import '../core/tools/city_policy_tools.dart' show CityPolicyTools;
import '../core/tools/trend_tools.dart' show TrendTools;
import '../core/tools/mcp_tools.dart' show McpTools;
import '../core/tools/memory_tools.dart' show MemoryTools;
import '../features/memory/data/memory_cache.dart';
import '../features/memory/data/self_improving_store.dart';
import '../features/tasks/data/task_service.dart';
import '../features/tasks/domain/task.dart';
import '../features/tasks/domain/task_due_planner.dart';
import '../core/skills/builtin/plan_skill.dart';
import '../core/skills/builtin/self_improving_skill.dart';
import '../core/skills/builtin/multi_search_skill.dart';
import '../core/skills/builtin/find_skills_skill.dart';
import '../core/skills/builtin/skill_creator_skill.dart';
import '../core/skills/builtin/humanizer_skill.dart';

export 'theme.dart';
export '../core/api/llm_client.dart' show LlmClient;
export '../features/chat/presentation/chat_page.dart' show settingsChangedProvider;

final navigationIndexProvider = StateProvider<int>((ref) => 0);
/// 导航中标记：为 true 时隐藏底部 Tab 栏，让组件导航全屏显示
final naviActiveProvider = StateProvider<bool>((ref) => false);
final keyboardVisibleProvider = StateProvider<bool>((ref) => false);

final themeModeProvider = StateNotifierProvider<ThemeModeNotifier, ThemeMode>((ref) {
  return ThemeModeNotifier();
});

class ThemeModeNotifier extends StateNotifier<ThemeMode> {
  ThemeModeNotifier() : super(ThemeMode.system) {
    _loadTheme();
  }

  Future<void> _loadTheme() async {
    final repo = SettingsRepository();
    final mode = await repo.getThemeMode();
    state = mode;
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    final repo = SettingsRepository();
    await repo.setThemeMode(mode);
    state = mode;
  }
}

final userAvatarProvider = StateProvider<String>((ref) => '');
final agentAvatarProvider = StateProvider<String>((ref) => '');

class AgentApp extends ConsumerWidget {
  const AgentApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final themeMode = ref.watch(themeModeProvider);
    final i18n = ref.watch(i18nProvider);
    final locale = i18n != null ? Locale(i18n.locale) : const Locale('zh');

    return MaterialApp(
      title: 'PocketAgent',
      theme: PixelTheme.lightTheme,
      darkTheme: PixelTheme.darkTheme,
      themeMode: themeMode,
      locale: locale,
      supportedLocales: const [Locale('zh'), Locale('en')],
      localizationsDelegates: [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      debugShowCheckedModeBanner: false,
      home: const MainPage(),
    );
  }
}

class MainPage extends ConsumerStatefulWidget {
  const MainPage({super.key});

  @override
  ConsumerState<MainPage> createState() => _MainPageState();
}

class _MainPageState extends ConsumerState<MainPage> {
  static bool _initialized = false;
  final List<StreamSubscription> _mcpWatchers = [];
  /// 已经创建过的 Tab 页下标（懒加载，避免启动即建地图 PlatformView）。
  final Set<int> _builtTabs = {0};
  Timer? _mcpReloadTimer;
  final List<StreamSubscription> _skillWatchers = [];
  Timer? _skillReloadTimer;

  @override
  void initState() {
    super.initState();
    _initCoreSystems();
    Future.microtask(() async {
      try {
        await _loadAvatars();
      } catch (e) {
        debugPrint('[Init] 异常: $e');
      }
    });
  }

  @override
  void dispose() {
    _mcpReloadTimer?.cancel();
    for (final sub in _mcpWatchers) {
      sub.cancel();
    }
    _mcpWatchers.clear();
    _skillReloadTimer?.cancel();
    for (final sub in _skillWatchers) {
      sub.cancel();
    }
    _skillWatchers.clear();
    super.dispose();
  }

  Future<void> _loadAvatars() async {
    final repo = SettingsRepository();
    final userPath = await repo.getUserAvatarPath();
    final agentPath = await repo.getAgentAvatarPath();
    if (mounted) {
      ref.read(userAvatarProvider.notifier).state = userPath;
      ref.read(agentAvatarProvider.notifier).state = agentPath;
    }
  }

  void _initCoreSystems() {
    if (_initialized) return;
    _initialized = true;

    ToolRegistry.instance.init();
    ToolRegistry.instance.registerModule(PhoneTools.module);
    ToolRegistry.instance.registerModule(AmapTools.module);
    ToolRegistry.instance.registerModule(CityPolicyTools.module);
    ToolRegistry.instance.registerModule(TrendTools.module);
    ToolRegistry.instance.registerModule(McpTools.module);
    ToolRegistry.instance.registerModule(MemoryTools.module);

    SkillRegistry.instance.registerAll([
      planSkill,
      selfImprovingSkill,
      multiSearchSkill,
      findSkillsSkill,
      skillCreatorSkill,
      humanizerSkill,
    ]);
    _restoreSkillState();
    Future.microtask(() async {
      // 先初始化并纠正心跳策略，再启动轮询：否则首次 tick 可能抢在迁移前补跑过期心跳。
      await TaskService.instance.initialize();
      await _ensureSelfImprovingHeartbeat();
      await TaskService.instance.initialize(startScheduler: true);
    });

    final pipeline = HookPipeline.instance;
    pipeline.register(HookEvent.onToolFailure, retryDecisionHook, priority: 100, name: 'retry');
    pipeline.register(HookEvent.beforeSend, piiDetectHook, priority: 5, name: 'pii-detect');
    pipeline.register(HookEvent.beforeCompaction, compactionWarningHook, priority: 10, name: 'compaction');

    // 延迟加载非关键模块，避免阻塞首帧渲染
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _deferredInit();
    });

    // 自动清理 7 天前的旧缓存文件（异步，不阻塞启动）
    _autoCleanCache();
  }

  void _deferredInit() {
    TimeOffsetService.instance.calibrate();
    _loadExternalSkills();
    _loadMcpServers();
  }

  void _autoCleanCache() {
    Future.microtask(() async {
      try {
        final result = await CacheCleaner.cleanOld(maxAgeDays: 7);
        if (result.deletedCount > 0) {
          debugPrint('[Cache] Auto-clean: deleted ${result.deletedCount} files, freed ${result.sizeLabel}');
        }
      } catch (_) {}
    });
  }

  /// 确保 self-improving 心跳任务存在（每日凌晨整理记忆）。
  /// 幂等：按标题查重。心跳是维护任务，错过就等下一个周期，不在启动时补跑。
  Future<void> _ensureSelfImprovingHeartbeat() async {
    try {
      await SelfImprovingStore.instance.ensureInitialized();
      final tasks = await TaskService.instance.listTasks();
      final existing = tasks.where((t) => t.title.contains('记忆整理心跳')).toList();
      if (existing.isNotEmpty) {
        // 旧版本创建的心跳可能是 run_once，会在一打开 App 时补跑，这里统一纠正。
        for (final task in existing) {
          if (task.catchUpPolicy == TaskDuePlanner.skip) continue;
          await TaskService.instance.repository.updateTask(
            task.copyWith(catchUpPolicy: TaskDuePlanner.skip, updatedAt: DateTime.now()),
          );
        }
        return;
      }

      final now = DateTime.now();
      final due = DateTime(now.year, now.month, now.day + 1, 4, 0); // 明天凌晨 4 点
      await TaskService.instance.createTask(
        title: '记忆整理心跳',
        description: 'self-improving 心跳：按 heartbeat 规则整理 self-improving/ 目录的'
            'memory.md（≤100 行）与 corrections.md（消化纠正→提升偏好→降级归档），'
            '并更新 heartbeat-state.md 的 lastRun/lastAction。',
        type: TaskType.recurring,
        dueAt: due,
        intervalSeconds: 86400,
        timeoutSeconds: 300,
        catchUpPolicy: TaskDuePlanner.skip,
      );
      debugPrint('[SelfImproving] heartbeat task created (daily 04:00)');
    } catch (e) {
      debugPrint('[SelfImproving] heartbeat setup failed: $e');
    }
  }

  Future<void> _restoreSkillState() async {
    final settings = SettingsRepository();
    final enabled = await settings.getEnabledSkillNames();
    // 内置技能始终启用；持久化列表只用于记住外部技能。
    final builtinNames = SkillRegistry.instance
        .getBySource(SkillSource.builtin)
        .map((s) => s.name);
    final merged = {...builtinNames, ...enabled};
    SkillRegistry.instance.setEnabledAll(merged.toList());
  }

  Future<void> _loadExternalSkills() async {
    try {
      final settings = SettingsRepository();
      final safUri = await settings.getSafUri();

      if (safUri.isNotEmpty && SafClient.isSupported) {
        final safClient = SafClient();
        final result = await SkillLoader.loadFromSafAuto(
          safClient: safClient,
          safUri: safUri,
        );
        _applySkillLoadResult(result);
      } else {
        final appDir = await _getAppDocumentsDir();
        await _reloadAllSkills(appDir);
        await _startSkillFileWatcher(appDir);
      }
    } catch (e) {
      debugPrint('[SkillLoader] 外部 skills 加载失败: $e');
    }
  }

  void _applySkillLoadResult(SkillLoadResult result) async {
    if (result.loaded.isNotEmpty) {
      debugPrint('[SkillLoader] ${result.summarize()}');
      for (final name in result.loaded) {
        debugPrint('[SkillLoader]   加载: $name');
      }
      final settings = SettingsRepository();
      // 合并时保留内置技能，避免外部技能加载后把内置的挤掉。
      final builtinNames = SkillRegistry.instance
          .getBySource(SkillSource.builtin)
          .map((s) => s.name);
      final current = await settings.getEnabledSkillNames();
      final merged = {...builtinNames, ...current, ...result.loaded};
      await settings.setEnabledSkillNames(merged.toList());
      SkillRegistry.instance.setEnabledAll(merged.toList());
    }
    if (result.errors.isNotEmpty) {
      debugPrint('[SkillLoader] 错误: ${result.errors.join("; ")}');
    }
  }

  Future<void> _reloadAllSkills(String appDir) async {
    final result = await SkillLoader.reload(appDir);
    _applySkillLoadResult(result);
    // 重载后重建监听器，覆盖新增/删除的 skill 目录
    await _startSkillFileWatcher(appDir);
  }

  void _onSkillChanged(String appDir) {
    _skillReloadTimer?.cancel();
    _skillReloadTimer = Timer(const Duration(seconds: 2), () {
      debugPrint('[SkillLoader] 检测到 SKILL.md 变更，正在热重载...');
      _reloadAllSkills(appDir);
    });
  }

  Future<void> _startSkillFileWatcher(String appDir) async {
    for (final sub in _skillWatchers) {
      sub.cancel();
    }
    _skillWatchers.clear();

    for (final relativePath in SkillLoader.scanPaths) {
      final scanDir = Directory('$appDir/$relativePath');
      if (!await scanDir.exists()) continue;

      // 监听父 skills 目录：检测子目录的增删（新 skill 创建 / 旧 skill 删除）
      final dirSub = scanDir.watch(events: FileSystemEvent.all).listen(
        (_) => _onSkillChanged(appDir),
        onError: (e) => debugPrint('[SkillLoader] 目录监听错误 ($relativePath): $e'),
      );
      _skillWatchers.add(dirSub);
      debugPrint('[SkillLoader] 已启动目录监听: $relativePath/');

      // 监听每个已有 SKILL.md 文件的修改
      await for (final entity in scanDir.list()) {
        if (entity is! Directory) continue;
        final skillMd = File('${entity.path}/SKILL.md');
        if (await skillMd.exists()) {
          final fileSub = skillMd.watch(events: FileSystemEvent.all).listen(
            (_) => _onSkillChanged(appDir),
            onError: (e) => debugPrint('[SkillLoader] 文件监听错误 (${entity.path}): $e'),
          );
          _skillWatchers.add(fileSub);
        }
      }
      debugPrint('[SkillLoader] 已启动 ${_skillWatchers.length} 个 skill 监听');
    }

    // 如果 .claude/skills 不存在，监听 .claude 目录以检测新建
    final claudeSkillsDir = Directory('$appDir/.claude/skills');
    if (!await claudeSkillsDir.exists()) {
      final claudeDir = Directory('$appDir/.claude');
      if (await claudeDir.exists()) {
        final sub = claudeDir.watch(events: FileSystemEvent.create).listen((event) {
          final path = event.path.replaceAll('\\', '/');
          if (path.endsWith('/skills') || path.contains('/skills/')) {
            _onSkillChanged(appDir);
          }
        });
        _skillWatchers.add(sub);
        debugPrint('[SkillLoader] 已启动父目录监听 (.claude/)');
      }
    }
  }

  Future<void> _loadMcpServers() async {
    try {
      final appDir = await _getAppDocumentsDir();
      await _reloadAllMcpServers(appDir);
      await _startMcpFileWatcher(appDir);
    } catch (e) {
      debugPrint('[MCP] 加载失败: $e');
    }
  }

  /// 核心重载逻辑：清空 → 文件加载 → 手动配置加载 → 工具发现 → 模块注册
  Future<void> _reloadAllMcpServers(String appDir) async {
    try {
      // 清除旧的动态模块，清空 registry
      ToolRegistry.instance.clearDynamicModules();
      McpRegistry.instance.clear();

      // 1. 从本地 .mcp.json / .claude/mcp.json 加载
      final loadResult = await McpLoader.loadFromWorkspace(appDir);
      if (loadResult.loaded.isNotEmpty) {
        debugPrint('[MCP] ${loadResult.summarize()}');
        for (final name in loadResult.loaded) {
          debugPrint('[MCP]   服务器: $name');
        }
      }
      if (loadResult.errors.isNotEmpty) {
        debugPrint('[MCP] 错误: ${loadResult.errors.join("; ")}');
      }

      // 2. 从 SettingsRepository 加载手动配置的 MCP 服务器
      final settings = SettingsRepository();
      final configuredServers = await settings.getMcpServersConfig();
      for (final config in configuredServers) {
        try {
          final serverConfig = McpServerConfig.fromJson(config['name'] as String, config);
          McpRegistry.instance.register(serverConfig);
          debugPrint('[MCP] 注册配置服务器: ${serverConfig.name}');
        } catch (e) {
          debugPrint('[MCP] 配置服务器加载失败: $e');
        }
      }

      if (McpRegistry.instance.serverCount > 0) {
        final discovered = await McpRegistry.instance.discoverAllTools();
        for (final entry in discovered.entries) {
          debugPrint('[MCP] ${entry.key}: 发现 ${entry.value.tools.length} 个工具');
        }

        final schemas = McpRegistry.instance.allToolSchemas;
        if (schemas.isNotEmpty) {
          ToolRegistry.instance.registerModule(McpToolModule.fromSchemas(schemas));
          debugPrint('[MCP] 共注入 ${schemas.length} 个 MCP 工具到 ToolRegistry (via McpToolModule)');
        }
      }
    } catch (e) {
      debugPrint('[MCP] 重载失败: $e');
    }
  }

  /// 启动 .mcp.json 文件监听，变更时自动热重载
  Future<void> _startMcpFileWatcher(String appDir) async {
    for (final sub in _mcpWatchers) {
      sub.cancel();
    }
    _mcpWatchers.clear();

    final watchedFiles = <String>{};
    for (final relativePath in McpLoader.configSearchPaths) {
      final file = File('$appDir/$relativePath');
      if (await file.exists()) {
        final sub = file.watch(events: FileSystemEvent.all).listen(
          (_) => _onMcpConfigChanged(appDir),
          onError: (e) => debugPrint('[MCP] 文件监听错误 ($relativePath): $e'),
        );
        _mcpWatchers.add(sub);
        watchedFiles.add(relativePath);
        debugPrint('[MCP] 已启动文件监听: $relativePath');
      }
    }

    // 如果有文件尚不存在，监听父目录以检测新建
    if (watchedFiles.length < McpLoader.configSearchPaths.length) {
      try {
        final dir = Directory(appDir);
        final sub = dir.watch(events: FileSystemEvent.create).listen((event) {
          final path = event.path.replaceAll('\\', '/');
          final isTarget = McpLoader.configSearchPaths.any((p) => path.endsWith('/$p'));
          if (isTarget) {
            debugPrint('[MCP] 检测到新配置文件: $path');
            _onMcpConfigChanged(appDir);
            _startMcpFileWatcher(appDir);
          }
        });
        _mcpWatchers.add(sub);
        debugPrint('[MCP] 已启动父目录监听 (等待配置文件创建)');
      } catch (_) {}
    }
  }

  void _onMcpConfigChanged(String appDir) {
    // 防抖：2 秒内的多次变更合并为一次重载
    _mcpReloadTimer?.cancel();
    _mcpReloadTimer = Timer(const Duration(seconds: 2), () {
      debugPrint('[MCP] 检测到 .mcp.json 变更，正在热重载...');
      _reloadAllMcpServers(appDir);
    });
  }

  Future<String> _getAppDocumentsDir() async {
    final dir = await getApplicationDocumentsDirectory();
    return dir.path;
  }

  @override
  Widget build(BuildContext context) {
    final currentIndex = ref.watch(navigationIndexProvider);
    final naviActive = ref.watch(naviActiveProvider);

    final pages = <Widget>[
      ChatPage(onNavigateToSettings: () => ref.read(navigationIndexProvider.notifier).state = 2),
      const MapPage(),
      const SettingsPage(),
    ];

    // 地图页含原生高德地图 PlatformView（大量 native heap + GL 纹理），
    // 首次切到该 Tab 时才创建，避免启动时常驻几百 MB。切过一次后由 IndexedStack 保留状态。
    _builtTabs.add(currentIndex);

    void goToTab(int index) {
      if (index == currentIndex) return;
      ref.read(navigationIndexProvider.notifier).state = index;
    }

    return Scaffold(
      resizeToAvoidBottomInset: false,
      body: IndexedStack(
          index: currentIndex,
          children: [
            pages[0],
            _builtTabs.contains(1) ? pages[1] : const SizedBox.shrink(),
            _builtTabs.contains(2) ? pages[2] : const SizedBox.shrink(),
          ],
      ),
      bottomNavigationBar: naviActive
          ? null
          : PixelNavBar(
              currentIndex: currentIndex,
              onTap: goToTab,
              showSettings: true,
              showMap: true,
              showCreation: false,
              labels: const ['对话', '地图', '设置'],
            ),
    );
  }
}

