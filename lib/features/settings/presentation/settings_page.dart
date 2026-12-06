import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';

import '../../../app/app.dart';
import '../../../core/i18n/i18n_provider.dart';
import '../../../core/mcp/mcp_client.dart';
import '../../../core/mcp/mcp_registry.dart';
import '../../../core/permission/permission_manager.dart';
import '../../../core/saf/saf_client.dart';
import '../../../core/storage/database_helper.dart';
import '../../../core/tools/tool_registry.dart';
import '../../../shared/utils/cache_cleaner.dart';
import '../../chat/presentation/chat_page.dart';
import '../../memory/presentation/memory_page.dart';
import '../../scripts/presentation/python_scripts_page.dart';
import '../data/settings_repository.dart';
import 'docs_list.dart';
import 'settings_dialogs.dart';
import 'widgets/settings_widgets.dart';

final settingsRepositoryProvider = Provider((ref) => SettingsRepository());

class SettingsPage extends ConsumerStatefulWidget {
  const SettingsPage({super.key});

  @override
  ConsumerState<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends ConsumerState<SettingsPage> {
  final _amapKeyController = TextEditingController();
  final _amapNativeKeyController = TextEditingController();
  double _temperature = SettingsRepository.defaultTemperature;
  int _inferenceTier = SettingsRepository.defaultInferenceTier;
  String _toolChoice = SettingsRepository.defaultToolChoice;
  bool _isLoading = true;
  bool _obscureAmapKey = true;
  bool _obscureAmapNativeKey = true;
  String _safUri = '';
  // ── API 预设（Provider Profiles） ──
  List<Map<String, dynamic>> _profiles = [];
  String _activeProfileId = '';
  String _editingProfileId = ''; // 空串 = 新建
  final _profileNameController = TextEditingController();
  final _profileUrlController = TextEditingController();
  final _profileKeyController = TextEditingController();
  final _profileModelController = TextEditingController();
  final _profileCtxController = TextEditingController();
  String _profileProtocol = 'anthropic';

  ThemeMode _themeMode = ThemeMode.system;
  String _language = 'zh';

  ({int count, int bytes})? _cacheSize;
  bool _cleaningCache = false;
  List<Map<String, dynamic>> _mcpServers = [];

  /// 子页面是独立路由，父 State 的 setState 不会重建它，
  /// 这里用 tick 主动通知二级页刷新。
  final _uiTick = ValueNotifier<int>(0);

  String _ctxPresetFor(String value) {
    const presets = ['8192', '32768', '131072', '204800', '262144', '524288', '1048576'];
    return presets.contains(value) ? value : '204800';
  }

  void _onProfileFieldChanged() {
    if (mounted) setState(() {});
  }

  @override
  void initState() {
    super.initState();
    _loadSettings();
    _loadMcpServers();
    _loadCacheSize();
    _amapKeyController.addListener(_onSettingChanged);
    _amapNativeKeyController.addListener(_onSettingChanged);
    for (final c in [_profileNameController, _profileUrlController,
        _profileKeyController, _profileModelController, _profileCtxController]) {
      c.addListener(_onProfileFieldChanged);
    }
  }

  @override
  void dispose() {
    for (final c in [_profileNameController, _profileUrlController,
        _profileKeyController, _profileModelController, _profileCtxController]) {
      c.removeListener(_onProfileFieldChanged);
    }
    _profileNameController.dispose();
    _amapKeyController.removeListener(_onSettingChanged);
    _amapNativeKeyController.removeListener(_onSettingChanged);
    _amapKeyController.dispose();
    _amapNativeKeyController.dispose();
    _uiTick.dispose();
    super.dispose();
  }

  void _onSettingChanged() {
    _autoSave();
  }

  Timer? _saveTimer;
  void _autoSave() {
    _saveTimer?.cancel();
    _saveTimer = Timer(const Duration(milliseconds: 600), () {
      _saveSettings();
    });
  }

  /// 刷新当前页与已打开的二级页
  void _refreshUi() {
    if (!mounted) return;
    setState(() {});
    _uiTick.value++;
  }

  Future<void> _loadSettings() async {
    final repo = ref.read(settingsRepositoryProvider);
    final amapKey = await repo.getAmapApiKey();
    final amapNativeKey = await repo.getAmapNativeApiKey();
    final safUri = await repo.getSafUri();
    final themeMode = await repo.getThemeMode();
    final language = await repo.getLanguage();
    final temperature = await repo.getTemperature();
    final inferenceTier = await repo.getInferenceTier();
    final toolChoice = await repo.getToolChoice();

    if (mounted) {
      setState(() {
        _amapKeyController.text = amapKey;
        _amapNativeKeyController.text = amapNativeKey;
        _safUri = safUri;
        _themeMode = themeMode;
        _language = language;
        _temperature = temperature;
        _inferenceTier = inferenceTier;
        _toolChoice = toolChoice;
        _isLoading = false;
      });
      await _loadProfiles();
    }
  }

  Future<void> _loadProfiles() async {
    final repo = ref.read(settingsRepositoryProvider);
    final profiles = await repo.getProfiles();
    final activeId = await repo.getActiveProfileId();

    if (!mounted) return;
    setState(() {
      _profiles = profiles;
      _activeProfileId = activeId;
    });
    final active = await repo.getActiveProfile();
    if (active != null && _profileNameController.text.isEmpty) {
      _fillProfileForm(active);
    }
    _uiTick.value++;
  }

  void _fillProfileForm(Map<String, dynamic> p) {
    _editingProfileId = (p['id'] as String?) ?? '';
    _profileNameController.text = (p['name'] as String?) ?? '';
    _profileProtocol = (p['protocol'] as String?) ?? 'anthropic';
    _profileUrlController.text = (p['baseUrl'] as String?) ?? '';
    _profileKeyController.text = (p['apiKey'] as String?) ?? '';
    _profileModelController.text = (p['model'] as String?) ?? '';
    _profileCtxController.text = ((p['contextWindow'] as int?) ?? 200000).toString();
    _refreshUi();
  }

  void _resetProfileForm() {
    _editingProfileId = '';
    _profileNameController.clear();
    _profileUrlController.clear();
    _profileKeyController.clear();
    _profileModelController.clear();
    _profileCtxController.text = '200000';
    _refreshUi();
  }

  Future<void> _saveProfile() async {
    final name = _profileNameController.text.trim();
    final url = _profileUrlController.text.trim();
    final model = _profileModelController.text.trim();
    if (name.isEmpty || url.isEmpty || model.isEmpty) {
      _snack('名称 / 地址 / 模型 ID 都不能为空');
      return;
    }
    final repo = ref.read(settingsRepositoryProvider);
    final id = _editingProfileId.isEmpty
        ? 'p_${DateTime.now().millisecondsSinceEpoch}'
        : _editingProfileId;
    // 编辑时 key 留空 = 保留已存值
    var key = _profileKeyController.text.trim();
    if (key.isEmpty && _editingProfileId.isNotEmpty) {
      final existing = _profiles.firstWhere((x) => x['id'] == id, orElse: () => {});
      key = (existing['apiKey'] as String?) ?? '';
    }
    final profile = {
      'id': id,
      'name': name,
      'protocol': _profileProtocol,
      'baseUrl': url,
      'apiKey': key,
      'model': model,
      'contextWindow': int.tryParse(_profileCtxController.text.trim()) ?? 200000,
    };
    await repo.saveProfile(profile);
    if (id == _activeProfileId || _activeProfileId.isEmpty) {
      await repo.setActiveProfileId(id);
      await ref.read(llmClientProvider.notifier).loadFromSettings();
    }
    await _loadProfiles();
    _fillProfileForm(profile);
    _snack('预设已保存');
  }

  Future<void> _activateProfile(String id) async {
    final repo = ref.read(settingsRepositoryProvider);
    await repo.setActiveProfileId(id);
    await ref.read(llmClientProvider.notifier).loadFromSettings();
    await _loadProfiles();
  }

  Future<void> _deleteProfile(String id) async {
    final ok = await _confirm('删除预设', '删除后该配置的 Key 与地址不再保留，确定删除？');
    if (!ok) return;
    final repo = ref.read(settingsRepositoryProvider);
    await repo.deleteProfile(id);
    if (_editingProfileId == id) _resetProfileForm();
    await ref.read(llmClientProvider.notifier).loadFromSettings();
    await _loadProfiles();
  }

  Future<void> _loadCacheSize() async {
    try {
      final info = await CacheCleaner.scanSize();
      if (mounted) setState(() => _cacheSize = info);
    } catch (_) {}
  }

  Future<void> _clearCache() async {
    final ok = await _confirm('清理缓存', '将删除预览图、临时文件等缓存，不影响对话与设置，继续？');
    if (!ok) return;
    setState(() => _cleaningCache = true);
    try {
      final info = await CacheCleaner.cleanAll();
      if (mounted) {
        setState(() {
          _cleaningCache = false;
          _cacheSize = (count: 0, bytes: 0);
        });
        _uiTick.value++;
        _snack('已清理 ${info.deletedCount} 个缓存项 (${_formatBytes(info.freedBytes)})');
      }
    } catch (e) {
      if (mounted) {
        setState(() => _cleaningCache = false);
        _snack('清理失败: $e');
      }
    }
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1048576) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1073741824) return '${(bytes / 1048576).toStringAsFixed(1)} MB';
    return '${(bytes / 1073741824).toStringAsFixed(1)} GB';
  }

  Future<void> _loadMcpServers() async {
    final repo = ref.read(settingsRepositoryProvider);
    final servers = await repo.getMcpServersConfig();
    if (mounted) {
      setState(() => _mcpServers = servers);
      _uiTick.value++;
    }
  }

  int get _mcpConnectedCount {
    int count = 0;
    for (final s in _mcpServers) {
      final name = s['name'] as String? ?? '';
      if (McpRegistry.instance.getServer(name)?.health.isConnected == true) count++;
    }
    return count;
  }

  Future<void> _refreshMcpHealth() async {
    try {
      await McpRegistry.instance.checkAllHealth();
    } catch (_) {}
    _refreshUi();
  }

  Future<void> _saveSettings() async {
    try {
      final repo = ref.read(settingsRepositoryProvider);
      await repo.setAmapApiKey(_amapKeyController.text.trim());
      await repo.setAmapNativeApiKey(_amapNativeKeyController.text.trim());
      await repo.setTemperature(_temperature);
      await repo.setInferenceTier(_inferenceTier);
      await repo.setToolChoice(_toolChoice);
      ref.read(settingsChangedProvider.notifier).notify();
    } catch (_) {}
  }

  Future<void> _pickSafDirectory() async {
    if (!SafClient.isSupported) return;
    final safClient = SafClient();
    final uri = await safClient.pickDirectory();
    if (uri == null) return;
    final persisted = await safClient.persistUriPermission(uri);
    if (!persisted) {
      _snack('权限持久化失败');
      return;
    }
    final repo = ref.read(settingsRepositoryProvider);
    await repo.setSafUri(uri);
    if (mounted) {
      setState(() => _safUri = uri);
      _uiTick.value++;
      _snack('外部存储已授权');
      ref.read(settingsChangedProvider.notifier).notify();
    }
  }

  Future<void> _clearSafUri() async {
    final ok = await _confirm('取消授权', '取消后文件将保存到应用私有目录，已保存的文件不会被删除。');
    if (!ok) return;
    final repo = ref.read(settingsRepositoryProvider);
    await repo.clearSafUri();
    if (mounted) {
      setState(() => _safUri = '');
      _uiTick.value++;
      ref.read(settingsChangedProvider.notifier).notify();
    }
  }

  String _t(String key, {String fallback = ''}) {
    final i18n = ref.read(i18nProvider);
    if (i18n == null) return fallback.isNotEmpty ? fallback : key;
    final result = i18n.t(key);
    return result == key && fallback.isNotEmpty ? fallback : result;
  }

  void _snack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(msg),
      behavior: SnackBarBehavior.floating,
      backgroundColor: PixelTheme.darkElevated,
    ));
  }

  Future<bool> _confirm(String title, String content) async {
    final r = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
        content: Text(content, style: const TextStyle(fontSize: 13.5, height: 1.5)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('取消')),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('确定', style: TextStyle(color: PixelTheme.error)),
          ),
        ],
      ),
    );
    return r == true;
  }

  void _open(Widget page) {
    Navigator.of(context).push(MaterialPageRoute(builder: (_) => page));
  }

  /// 二级页内容用 tick 包一层，保证父级状态变更后即时刷新
  Widget _live(Widget Function(BuildContext) builder) {
    return ValueListenableBuilder<int>(
      valueListenable: _uiTick,
      builder: (ctx, _, __) => builder(ctx),
    );
  }

  // ═══════════════════════════════════════════
  // 一级页
  // ═══════════════════════════════════════════

  @override
  Widget build(BuildContext context) {
    return SettingsScaffold(
      title: _t('settings.title', fallback: '设置'),
      children: [
        _live((ctx) => _isLoading
            ? const Padding(
                padding: EdgeInsets.only(top: 140),
                child: Center(child: CircularProgressIndicator(color: PixelTheme.brandBlue)),
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const SettingsSectionLabel('通用'),
                  SettingsGroup(children: [
                    SettingsTile(
                      icon: Icons.contrast_rounded,
                      iconColor: PixelTheme.brandBlue,
                      title: _t('settings.theme', fallback: '外观'),
                      trailing: SettingsSegmented(
                        compact: true,
                        selected: _themeMode == ThemeMode.system
                            ? 0
                            : (_themeMode == ThemeMode.light ? 1 : 2),
                        onChanged: (i) {
                          final mode = i == 0
                              ? ThemeMode.system
                              : (i == 1 ? ThemeMode.light : ThemeMode.dark);
                          setState(() => _themeMode = mode);
                          ref.read(themeModeProvider.notifier).setThemeMode(mode);
                        },
                        options: const [
                          SettingsSegOption(icon: Icons.brightness_auto_rounded),
                          SettingsSegOption(icon: Icons.light_mode_rounded),
                          SettingsSegOption(icon: Icons.dark_mode_rounded),
                        ],
                      ),
                    ),
                    SettingsTile(
                      icon: Icons.translate_rounded,
                      iconColor: const Color(0xFF8B5CF6),
                      title: _t('settings.language', fallback: '语言'),
                      trailing: SettingsSegmented(
                        compact: true,
                        selected: _language == 'zh' ? 0 : 1,
                        onChanged: (i) {
                          final lang = i == 0 ? 'zh' : 'en';
                          setState(() => _language = lang);
                          ref.read(i18nProvider.notifier).switchLanguage(lang);
                        },
                        options: const [
                          SettingsSegOption(label: '中文'),
                          SettingsSegOption(label: 'EN'),
                        ],
                      ),
                    ),
                  ]),

                  const SettingsSectionLabel('助手'),
                  SettingsGroup(children: [
                    SettingsTile(
                      icon: Icons.face_outlined,
                      iconColor: const Color(0xFFF59E0B),
                      title: '用户档案',
                      subtitle: _avatarSummary(),
                      chevron: true,
                      onTap: () => _open(_profileSubpage()),
                    ),
                    SettingsTile(
                      icon: Icons.smart_toy_outlined,
                      iconColor: PixelTheme.brandBlue,
                      title: '模型与推理',
                      subtitle: _modelSummary(),
                      chevron: true,
                      onTap: () => _open(_modelSubpage()),
                    ),
                    SettingsTile(
                      icon: Icons.psychology_outlined,
                      iconColor: const Color(0xFF10B981),
                      title: _t('settings.user_memory', fallback: '用户记忆'),
                      subtitle: '查看和管理 AI 学到的偏好与习惯',
                      chevron: true,
                      onTap: () => _open(const MemoryPage()),
                    ),
                    SettingsTile(
                      icon: Icons.terminal_rounded,
                      iconColor: const Color(0xFF6366F1),
                      title: 'Python 脚本',
                      subtitle: '保存常用脚本，随时或定时运行',
                      chevron: true,
                      onTap: () => _open(const PythonScriptsPage()),
                    ),
                  ]),

                  const SettingsSectionLabel('连接'),
                  SettingsGroup(children: [
                    SettingsTile(
                      icon: Icons.map_outlined,
                      iconColor: const Color(0xFF06B6D4),
                      title: '高德地图 Key',
                      subtitle: _amapConfigured() ? '已配置 · 地图与算路可用' : '未配置 · 地图无法加载',
                      trailing: SettingsDot(active: _amapConfigured()),
                      chevron: true,
                      onTap: () => _open(_amapSubpage()),
                    ),
                    SettingsTile(
                      icon: Icons.hub_outlined,
                      iconColor: const Color(0xFF3B82F6),
                      title: 'MCP 服务器',
                      subtitle: _mcpServers.isEmpty
                          ? '未配置 · 可为 AI 扩展工具'
                          : '${_mcpServers.length} 个服务器 · $_mcpConnectedCount 个在线',
                      chevron: true,
                      onTap: () => _open(_mcpSubpage()),
                    ),
                  ]),

                  if (Platform.isAndroid) ...[
                    const SettingsSectionLabel('数据'),
                    SettingsGroup(children: [
                      SettingsTile(
                        icon: Icons.sd_storage_outlined,
                        iconColor: const Color(0xFF14B8A6),
                        title: _t('settings.external_storage', fallback: '外部存储'),
                        subtitle: _safUri.isNotEmpty ? '已授权外部目录' : '未授权 · 保存到应用私有目录',
                        trailing: SettingsDot(active: _safUri.isNotEmpty),
                        chevron: true,
                        onTap: () => _open(_storageSubpage()),
                      ),
                      SettingsTile(
                        icon: Icons.cleaning_services_outlined,
                        iconColor: const Color(0xFFF97316),
                        title: '应用缓存',
                        subtitle: _cacheSize != null
                            ? '${_cacheSize!.count} 项 · ${_formatBytes(_cacheSize!.bytes)}'
                            : '统计中…',
                        chevron: true,
                        onTap: _cleaningCache ? null : _clearCache,
                      ),
                    ]),
                  ],

                  const SettingsSectionLabel('关于'),
                  SettingsGroup(children: [
                    SettingsTile(
                      icon: Icons.menu_book_outlined,
                      iconColor: const Color(0xFF8B5CF6),
                      title: '使用文档',
                      subtitle: '全部功能与用法速查',
                      chevron: true,
                      onTap: () => _open(const SettingsScaffold(
                        title: '使用文档',
                        showBack: true,
                        children: [DocsList()],
                      )),
                    ),
                    SettingsTile(
                      icon: Icons.info_outline_rounded,
                      iconColor: PixelTheme.textMuted,
                      title: '关于与说明',
                      subtitle: '协议、Base URL 约定与提示',
                      chevron: true,
                      onTap: () => _open(_aboutSubpage()),
                    ),
                  ]),
                ],
              )),
      ],
    );
  }

  bool _amapConfigured() =>
      _amapKeyController.text.trim().isNotEmpty || _amapNativeKeyController.text.trim().isNotEmpty;

  String _avatarSummary() {
    final user = ref.watch(userAvatarProvider);
    final agent = ref.watch(agentAvatarProvider);
    if (user.isEmpty && agent.isEmpty) return '使用默认头像';
    if (user.isNotEmpty && agent.isNotEmpty) return '用户与智能体均已设置';
    return user.isNotEmpty ? '已设置用户头像' : '已设置智能体头像';
  }

  String _modelSummary() {
    if (_profiles.isEmpty) return '未配置 API 预设';
    final active = _profiles.firstWhere(
      (x) => x['id'] == _activeProfileId,
      orElse: () => _profiles.first,
    );
    final model = (active['model'] as String?) ?? '';
    return '$model · 温度 ${_temperature.toStringAsFixed(1)}';
  }

  // ═══════════════════════════════════════════
  // 二级页：用户档案
  // ═══════════════════════════════════════════

  Widget _profileSubpage() {
    return SettingsScaffold(
      title: '用户档案',
      showBack: true,
      children: [
        _live((ctx) {
          final userPath = ref.watch(userAvatarProvider);
          final agentPath = ref.watch(agentAvatarProvider);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SettingsGroup(
                padding: const EdgeInsets.symmetric(vertical: 20, horizontal: 8),
                children: [
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                    children: [
                      _avatarSlot(
                        label: '用户',
                        imagePath: userPath,
                        onTap: () => _pickAvatar(isAgent: false),
                        onClear: userPath.isNotEmpty ? () => _clearAvatar(isAgent: false) : null,
                      ),
                      _avatarSlot(
                        label: '智能体',
                        imagePath: agentPath,
                        onTap: () => _pickAvatar(isAgent: true),
                        onClear: agentPath.isNotEmpty ? () => _clearAvatar(isAgent: true) : null,
                      ),
                    ],
                  ),
                ],
              ),
              const SettingsNote('头像用于对话气泡和智能体形象，选择图片后可裁剪为 1:1 正方形。'),
            ],
          );
        }),
      ],
    );
  }

  Widget _avatarSlot({
    required String label,
    required String imagePath,
    required VoidCallback onTap,
    VoidCallback? onClear,
  }) {
    final isDark = SettingsTokens.isDark(context);
    final hasCustom = imagePath.isNotEmpty && File(imagePath).existsSync();
    return Column(children: [
      GestureDetector(
        onTap: onTap,
        child: Stack(children: [
          Container(
            width: 84,
            height: 84,
            decoration: BoxDecoration(
              color: SettingsTokens.fill(context),
              borderRadius: BorderRadius.circular(22),
              border: Border.all(color: SettingsTokens.hairline(context), width: 1),
            ),
            clipBehavior: Clip.antiAlias,
            child: hasCustom
                ? Image.file(File(imagePath), fit: BoxFit.cover)
                : Icon(Icons.person_rounded,
                    size: 38, color: isDark ? PixelTheme.darkTextMuted : PixelTheme.textMuted),
          ),
          Positioned(
            right: 0,
            bottom: 0,
            child: Container(
              width: 24,
              height: 24,
              decoration: BoxDecoration(
                color: PixelTheme.brandBlue,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: SettingsTokens.panel(context), width: 2),
              ),
              child: const Icon(Icons.edit_rounded, size: 12, color: Colors.white),
            ),
          ),
        ]),
      ),
      const SizedBox(height: 8),
      Text(label, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w500, color: SettingsTokens.title(context))),
      if (onClear != null)
        GestureDetector(
          onTap: onClear,
          behavior: HitTestBehavior.opaque,
          child: Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text('清除', style: TextStyle(fontSize: 11, color: PixelTheme.error.withValues(alpha: 0.85))),
          ),
        ),
    ]);
  }

  Future<void> _pickAvatar({required bool isAgent}) async {
    try {
      final ok = await PermissionManager().request(context, AppPermission.storage);
      if (!ok) return;
      final picker = ImagePicker();
      final xFile = await picker.pickImage(source: ImageSource.gallery);
      if (xFile == null) return;

      final imageBytes = await xFile.readAsBytes();
      if (!mounted) return;

      final croppedBytes = await showDialog<Uint8List>(
        context: context,
        barrierDismissible: false,
        builder: (ctx) => CropDialog(imageBytes: imageBytes, title: isAgent ? '裁剪智能体头像' : '裁剪用户头像'),
      );
      if (croppedBytes == null || !mounted) return;

      final dir = await getApplicationDocumentsDirectory();
      final name = isAgent ? 'agent_avatar.png' : 'user_avatar.png';
      final dest = File('${dir.path}/$name');
      await dest.writeAsBytes(croppedBytes);

      final repo = ref.read(settingsRepositoryProvider);
      if (isAgent) {
        await repo.setAgentAvatarPath(dest.path);
        ref.read(agentAvatarProvider.notifier).state = dest.path;
      } else {
        await repo.setUserAvatarPath(dest.path);
        ref.read(userAvatarProvider.notifier).state = dest.path;
      }
      _refreshUi();
    } catch (e) {
      _snack('设置头像失败: $e');
    }
  }

  Future<void> _clearAvatar({required bool isAgent}) async {
    final repo = ref.read(settingsRepositoryProvider);
    if (isAgent) {
      await repo.setAgentAvatarPath('');
      ref.read(agentAvatarProvider.notifier).state = '';
    } else {
      await repo.setUserAvatarPath('');
      ref.read(userAvatarProvider.notifier).state = '';
    }
    _refreshUi();
  }

  // ═══════════════════════════════════════════
  // 二级页：模型与推理
  // ═══════════════════════════════════════════

  Widget _modelSubpage() {
    return SettingsScaffold(
      title: '模型与推理',
      showBack: true,
      trailing: IconButton(
        icon: const Icon(Icons.add_rounded, size: 22),
        color: PixelTheme.brandBlue,
        onPressed: () {
          _resetProfileForm();
          _open(_profileEditSubpage());
        },
      ),
      children: [
        _live((ctx) {
          final isDark = SettingsTokens.isDark(context);
          final primary = SettingsTokens.title(context);
          final muted = SettingsTokens.muted(context);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SettingsSectionLabel('API 预设'),
              if (_profiles.isEmpty)
                SettingsGroup(children: [
                  SettingsTile(
                    icon: Icons.add_circle_outline_rounded,
                    iconColor: PixelTheme.brandBlue,
                    title: '新建 API 预设',
                    subtitle: '填写 Base URL、Key 和模型 ID 即可开始对话',
                    chevron: true,
                    onTap: () {
                      _resetProfileForm();
                      _open(_profileEditSubpage());
                    },
                  ),
                ])
              else
                SettingsGroup(children: [
                  for (final p in _profiles)
                    SettingsTile(
                      icon: (p['id'] as String) == _activeProfileId
                          ? Icons.check_circle_rounded
                          : Icons.circle_outlined,
                      iconColor: (p['id'] as String) == _activeProfileId
                          ? PixelTheme.success
                          : muted,
                      title: (p['name'] as String?) ?? '',
                      subtitle:
                          '${p['model'] ?? ''} · ${_hostOf((p['baseUrl'] as String?) ?? '')}',
                      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                          decoration: BoxDecoration(
                            color: ((p['protocol'] as String?) == 'openai'
                                    ? const Color(0xFF10B981)
                                    : const Color(0xFFF59E0B))
                                .withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(5),
                          ),
                          child: Text(
                            ((p['protocol'] as String?) == 'openai') ? 'OpenAI' : 'Anthropic',
                            style: TextStyle(
                              fontSize: 9.5,
                              color: (p['protocol'] as String?) == 'openai'
                                  ? const Color(0xFF059669)
                                  : const Color(0xFFD97706),
                            ),
                          ),
                        ),
                        IconButton(
                          visualDensity: VisualDensity.compact,
                          icon: Icon(Icons.delete_outline_rounded, size: 18, color: muted),
                          onPressed: () => _deleteProfile((p['id'] as String)),
                        ),
                      ]),
                      onTap: () {
                        if ((p['id'] as String) != _activeProfileId) {
                          _activateProfile(p['id'] as String);
                        }
                        _fillProfileForm(p);
                        _open(_profileEditSubpage());
                      },
                    ),
                ]),

              const SettingsSectionLabel('生成参数'),
              SettingsGroup(children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 12, 14, 4),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(children: [
                        Text(_t('settings.temperature', fallback: '温度'),
                            style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w500, color: primary)),
                        const Spacer(),
                        Text(_temperature.toStringAsFixed(1),
                            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: PixelTheme.brandBlue)),
                      ]),
                      Text('越低越稳定，越高越发散',
                          style: TextStyle(fontSize: 11.5, color: muted)),
                      SliderTheme(
                        data: SliderTheme.of(context).copyWith(
                          trackHeight: 3,
                          overlayShape: const RoundSliderOverlayShape(overlayRadius: 14),
                          thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
                        ),
                        child: Slider(
                          value: _temperature,
                          min: 0.1,
                          max: 1.0,
                          divisions: 9,
                          activeColor: PixelTheme.brandBlue,
                          inactiveColor: isDark ? const Color(0xFF2C2C42) : const Color(0xFFE3E5EC),
                          onChanged: (v) {
                            setState(() => _temperature = double.parse(v.toStringAsFixed(1)));
                            _autoSave();
                            _uiTick.value++;
                          },
                        ),
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 10, 14, 14),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(_t('settings.inference_tier', fallback: '推理挡位'),
                          style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w500, color: primary)),
                      const SizedBox(height: 2),
                      Text('思考预算 = 最大 Token × 35%，输出预留 65%',
                          style: TextStyle(fontSize: 11.5, color: muted)),
                      const SizedBox(height: 10),
                      SettingsSegmented(
                        selected: _inferenceTier,
                        onChanged: (i) {
                          setState(() => _inferenceTier = i);
                          _autoSave();
                          _uiTick.value++;
                        },
                        options: [
                          for (final t in SettingsRepository.inferenceTiers)
                            SettingsSegOption(label: t.name),
                        ],
                      ),
                    ],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
                  child: Row(children: [
                    Expanded(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text('工具调用策略',
                            style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w500, color: primary)),
                        Text('Auto 由模型决定，Any 强制至少调用一个工具',
                            style: TextStyle(fontSize: 11.5, color: muted)),
                      ]),
                    ),
                    const SizedBox(width: 8),
                    SettingsSegmented(
                      compact: true,
                      selected: _toolChoice == 'auto' ? 0 : 1,
                      onChanged: (i) {
                        setState(() => _toolChoice = i == 0 ? 'auto' : 'any');
                        _autoSave();
                        _uiTick.value++;
                      },
                      options: const [
                        SettingsSegOption(label: 'Auto'),
                        SettingsSegOption(label: 'Any'),
                      ],
                    ),
                  ]),
                ),
              ]),
            ],
          );
        }),
      ],
    );
  }

  String _hostOf(String url) {
    try {
      final u = Uri.parse(url);
      return u.host.isEmpty ? url : u.host;
    } catch (_) {
      return url;
    }
  }

  Widget _profileEditSubpage() {
    return SettingsScaffold(
      title: _editingProfileId.isEmpty ? '新建预设' : '编辑预设',
      showBack: true,
      trailing: TextButton(
        onPressed: _saveProfile,
        child: const Text('保存', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: PixelTheme.brandBlue)),
      ),
      children: [
        _live((ctx) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SettingsGroup(
                showDivider: false,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 14, 14, 14),
                    child: Column(children: [
                      SettingsField(controller: _profileNameController, label: '预设名称', hint: '例如 官方 / 中转'),
                      const SizedBox(height: 14),
                      SettingsField(
                        controller: _profileUrlController,
                        label: 'API 地址 (Base URL)',
                        hint: 'https://api.example.com/v1',
                        keyboardType: TextInputType.url,
                      ),
                      const SizedBox(height: 14),
                      SettingsField(
                        controller: _profileKeyController,
                        label: 'API Key',
                        hint: _editingProfileId.isEmpty ? 'sk-...' : '留空则保留原 Key',
                        obscure: true,
                      ),
                      const SizedBox(height: 14),
                      SettingsField(controller: _profileModelController, label: '模型 ID', hint: 'claude-sonnet-4-5'),
                      const SizedBox(height: 14),
                      Row(children: [
                        Text('协议', style: TextStyle(fontSize: 12, color: SettingsTokens.muted(context))),
                        const Spacer(),
                        SettingsSegmented(
                          compact: true,
                          selected: _profileProtocol == 'anthropic' ? 0 : 1,
                          onChanged: (i) {
                            setState(() => _profileProtocol = i == 0 ? 'anthropic' : 'openai');
                            _uiTick.value++;
                          },
                          options: const [
                            SettingsSegOption(label: 'Anthropic'),
                            SettingsSegOption(label: 'OpenAI'),
                          ],
                        ),
                      ]),
                      const SizedBox(height: 14),
                      Row(children: [
                        Expanded(
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Text('上下文窗口', style: TextStyle(fontSize: 12, color: SettingsTokens.muted(context))),
                            const SizedBox(height: 2),
                            Text('${_profileCtxController.text} tokens',
                                style: TextStyle(fontSize: 13, color: SettingsTokens.title(context))),
                          ]),
                        ),
                        DropdownButton<String>(
                          value: _ctxPresetFor(_profileCtxController.text),
                          underline: const SizedBox.shrink(),
                          borderRadius: BorderRadius.circular(12),
                          items: const [
                            DropdownMenuItem(value: '8192', child: Text('8K', style: TextStyle(fontSize: 13))),
                            DropdownMenuItem(value: '32768', child: Text('32K', style: TextStyle(fontSize: 13))),
                            DropdownMenuItem(value: '131072', child: Text('128K', style: TextStyle(fontSize: 13))),
                            DropdownMenuItem(value: '204800', child: Text('200K', style: TextStyle(fontSize: 13))),
                            DropdownMenuItem(value: '262144', child: Text('256K', style: TextStyle(fontSize: 13))),
                            DropdownMenuItem(value: '524288', child: Text('512K', style: TextStyle(fontSize: 13))),
                            DropdownMenuItem(value: '1048576', child: Text('1M', style: TextStyle(fontSize: 13))),
                          ],
                          onChanged: (v) {
                            if (v != null) {
                              _profileCtxController.text = v;
                              _uiTick.value++;
                            }
                          },
                        ),
                      ]),
                    ]),
                  ),
                ],
              ),
              const SettingsNote('Base URL 需包含版本前缀，例如 https://api.openai.com/v1；Anthropic 官方为 https://api.anthropic.com。'),
              if (_editingProfileId.isNotEmpty) ...[
                const SizedBox(height: 16),
                SettingsGroup(children: [
                  SettingsTile(
                    icon: Icons.delete_outline_rounded,
                    iconColor: PixelTheme.error,
                    title: '删除这个预设',
                    destructive: true,
                    onTap: () async {
                      await _deleteProfile(_editingProfileId);
                      if (mounted) Navigator.of(context).maybePop();
                    },
                  ),
                ]),
              ],
            ],
          );
        }),
      ],
    );
  }

  // ═══════════════════════════════════════════
  // 二级页：高德 Key
  // ═══════════════════════════════════════════

  Widget _amapSubpage() {
    return SettingsScaffold(
      title: '高德地图 Key',
      showBack: true,
      children: [
        _live((ctx) {
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SettingsGroup(
                showDivider: false,
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 16, 14, 16),
                    child: Column(children: [
                      SettingsField(
                        controller: _amapKeyController,
                        label: 'Web 服务 Key',
                        hint: '用于检索、算路等 HTTP API',
                        obscure: _obscureAmapKey,
                        suffix: IconButton(
                          icon: Icon(
                            _obscureAmapKey ? Icons.visibility_off_rounded : Icons.visibility_rounded,
                            size: 18,
                            color: SettingsTokens.muted(context),
                          ),
                          onPressed: () {
                            setState(() => _obscureAmapKey = !_obscureAmapKey);
                            _uiTick.value++;
                          },
                        ),
                      ),
                      const SizedBox(height: 16),
                      SettingsField(
                        controller: _amapNativeKeyController,
                        label: 'Android SDK Key',
                        hint: '用于地图瓦片、定位与导航渲染',
                        obscure: _obscureAmapNativeKey,
                        suffix: IconButton(
                          icon: Icon(
                            _obscureAmapNativeKey ? Icons.visibility_off_rounded : Icons.visibility_rounded,
                            size: 18,
                            color: SettingsTokens.muted(context),
                          ),
                          onPressed: () {
                            setState(() => _obscureAmapNativeKey = !_obscureAmapNativeKey);
                            _uiTick.value++;
                          },
                        ),
                      ),
                    ]),
                  ),
                ],
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(4, 12, 4, 0),
                child: Row(children: [
                  SettingsDot(active: _amapConfigured()),
                  const SizedBox(width: 6),
                  Text(
                    _amapConfigured() ? '已配置，修改后自动生效' : '未配置，地图页将无法加载底图',
                    style: TextStyle(fontSize: 11.5, color: SettingsTokens.muted(context)),
                  ),
                ]),
              ),
              const SettingsNote('Android SDK Key 需在高德控制台绑定包名与签名 SHA1，否则底图与导航会鉴权失败。'),
            ],
          );
        }),
      ],
    );
  }

  // ═══════════════════════════════════════════
  // 二级页：MCP
  // ═══════════════════════════════════════════

  Widget _mcpSubpage() {
    return SettingsScaffold(
      title: 'MCP 服务器',
      showBack: true,
      trailing: IconButton(
        icon: const Icon(Icons.add_rounded, size: 22),
        color: PixelTheme.brandBlue,
        onPressed: () => _showMcpServerDialog(SettingsTokens.isDark(context)),
      ),
      children: [
        _live((ctx) {
          final isDark = SettingsTokens.isDark(context);
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_mcpServers.isEmpty)
                SettingsGroup(children: [
                  SettingsTile(
                    icon: Icons.add_circle_outline_rounded,
                    iconColor: PixelTheme.primary,
                    title: '添加 MCP 服务器',
                    subtitle: 'JSON 模板一键配置，支持 HTTP transport',
                    chevron: true,
                    onTap: () => _showMcpServerDialog(isDark),
                  ),
                ])
              else ...[
                const SettingsSectionLabel('已配置'),
                SettingsGroup(children: [
                  for (final s in _mcpServers) _mcpServerTile(s, isDark),
                ]),
                Padding(
                  padding: const EdgeInsets.only(top: 14),
                  child: Row(children: [
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: _refreshMcpHealth,
                        icon: const Icon(Icons.refresh_rounded, size: 16),
                        label: const Text('检查连接', style: TextStyle(fontSize: 13)),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: PixelTheme.brandBlue,
                          side: BorderSide(color: PixelTheme.brandBlue.withValues(alpha: 0.4)),
                          padding: const EdgeInsets.symmetric(vertical: 11),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                        ),
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: OutlinedButton.icon(
                        onPressed: () => _showMcpServerDialog(isDark),
                        icon: const Icon(Icons.add_rounded, size: 16),
                        label: const Text('添加服务器', style: TextStyle(fontSize: 13)),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: PixelTheme.primary,
                          side: BorderSide(color: PixelTheme.primary.withValues(alpha: 0.4)),
                          padding: const EdgeInsets.symmetric(vertical: 11),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                        ),
                      ),
                    ),
                  ]),
                ),
              ],
              const SettingsNote('MCP 服务器可为 AI 提供额外工具能力，添加后自动发现工具并注入对话。'),
            ],
          );
        }),
      ],
    );
  }

  Widget _mcpServerTile(Map<String, dynamic> server, bool isDark) {
    final serverName = server['name'] as String? ?? '';
    final client = McpRegistry.instance.getServer(serverName);
    final connected = client?.health.isConnected == true;
    final toolCount = client?.tools.length ?? 0;

    return SettingsTile(
      icon: Icons.extension_outlined,
      iconColor: connected ? PixelTheme.success : SettingsTokens.muted(context),
      title: serverName,
      subtitle: connected
          ? (toolCount > 0 ? '已连接 · $toolCount 个工具' : '已连接')
          : '未连接',
      trailing: Row(mainAxisSize: MainAxisSize.min, children: [
        IconButton(
          visualDensity: VisualDensity.compact,
          icon: Icon(Icons.edit_outlined, size: 18, color: SettingsTokens.muted(context)),
          onPressed: () => _showMcpServerDialog(isDark, existing: server),
        ),
        IconButton(
          visualDensity: VisualDensity.compact,
          icon: const Icon(Icons.delete_outline_rounded, size: 18, color: PixelTheme.error),
          onPressed: () => _deleteMcpServer(serverName),
        ),
      ]),
    );
  }

  Future<void> _showMcpServerDialog(bool isDark, {Map<String, dynamic>? existing}) async {
    final result = await showModalBottomSheet<Map<String, dynamic>>(
      context: context,
      isScrollControlled: true,
      useRootNavigator: true,
      backgroundColor: isDark ? PixelTheme.darkSurface : PixelTheme.surface,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (ctx) => McpServerSheet(isDark: isDark, existing: existing),
    );
    if (result != null && mounted) {
      final repo = ref.read(settingsRepositoryProvider);
      await repo.addMcpServer(result);
      await _syncMcpToRegistry(result);
      await _loadMcpServers();
    }
  }

  Future<void> _syncMcpToRegistry(Map<String, dynamic> config) async {
    try {
      final serverConfig = McpServerConfig.fromJson(config['name'] as String, config);
      McpRegistry.instance.register(serverConfig);
      await McpRegistry.instance.discoverAllTools();
      final schemas = McpRegistry.instance.allToolSchemas;
      if (schemas.isNotEmpty) {
        ToolRegistry.instance.registerModule(McpToolModule.fromSchemas(schemas));
      }
    } catch (e) {
      debugPrint('[MCP] sync error: $e');
    }
  }

  Future<void> _deleteMcpServer(String name) async {
    final ok = await _confirm('删除 MCP 服务器', '确定要删除 "$name" 吗？删除后该服务器提供的工具将不可用。');
    if (!ok || !mounted) return;
    final repo = ref.read(settingsRepositoryProvider);
    await repo.removeMcpServer(name);
    McpRegistry.instance.unregister(name);
    await _loadMcpServers();
  }

  // ═══════════════════════════════════════════
  // 二级页：外部存储
  // ═══════════════════════════════════════════

  Widget _storageSubpage() {
    return SettingsScaffold(
      title: _t('settings.external_storage', fallback: '外部存储'),
      showBack: true,
      children: [
        _live((ctx) {
          final authorized = _safUri.isNotEmpty;
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SettingsGroup(children: [
                SettingsTile(
                  icon: authorized ? Icons.folder_rounded : Icons.folder_open_rounded,
                  iconColor: authorized ? PixelTheme.success : const Color(0xFF14B8A6),
                  title: authorized ? '已授权外部目录' : '授权外部目录',
                  subtitle: authorized
                      ? Uri.decodeComponent(_safUri.split('/').last)
                      : '授权后文件保存到外部目录',
                  trailing: SettingsDot(active: authorized),
                  onTap: authorized ? null : _pickSafDirectory,
                ),
                if (authorized)
                  SettingsTile(
                    icon: Icons.link_off_rounded,
                    iconColor: PixelTheme.error,
                    title: '取消授权',
                    destructive: true,
                    onTap: _clearSafUri,
                  ),
              ]),
              const SettingsSectionLabel('缓存'),
              SettingsGroup(children: [
                SettingsTile(
                  icon: Icons.cleaning_services_outlined,
                  iconColor: const Color(0xFFF97316),
                  title: '应用缓存',
                  subtitle: _cacheSize != null
                      ? '${_cacheSize!.count} 项 · ${_formatBytes(_cacheSize!.bytes)}'
                      : '统计中…',
                  trailing: _cleaningCache
                      ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : TextButton(
                          onPressed: _clearCache,
                          child: const Text('清理', style: TextStyle(fontSize: 12.5, color: PixelTheme.warning)),
                        ),
                ),
              ]),
              const SettingsNote('未授权外部目录时，文件工具只能读写应用私有目录。'),
            ],
          );
        }),
      ],
    );
  }

  // ═══════════════════════════════════════════
  // 二级页：关于与说明
  // ═══════════════════════════════════════════

  Widget _aboutSubpage() {
    return SettingsScaffold(
      title: '关于与说明',
      showBack: true,
      children: [
        SettingsGroup(
          showDivider: false,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 14, 14, 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _aboutBlock('协议', 'OpenAI 兼容（/chat/completions）或 Anthropic（/v1/messages）'),
                  const SizedBox(height: 14),
                  _aboutBlock('Base URL 约定', 'https://api.openai.com/v1\nhttps://api.deepseek.com/v1\nhttps://api.anthropic.com'),
                  const SizedBox(height: 14),
                  _aboutBlock('提示', '工具调用与流式输出在两种协议下行为一致；联网搜索建议接入 MCP 搜索服务。'),
                  const SizedBox(height: 14),
                  const _CacheStatsBlock(),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _aboutBlock(String title, String body) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: SettingsTokens.body(context))),
        const SizedBox(height: 4),
        SelectableText(body, style: TextStyle(fontSize: 13, height: 1.55, color: SettingsTokens.title(context))),
      ],
    );
  }
}

/// 聚合最近若干次会话的缓存命中情况（来自 agent_traces 的 cache 汇总）。
class _CacheStatsBlock extends StatefulWidget {
  const _CacheStatsBlock();

  @override
  State<_CacheStatsBlock> createState() => _CacheStatsBlockState();
}

class _CacheStatsBlockState extends State<_CacheStatsBlock> {
  Map<String, dynamic>? _stats;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    Map<String, dynamic> stats;
    try {
      stats = await DatabaseHelper.instance.getCacheStats(limit: 50);
    } catch (_) {
      stats = const {};
    }
    if (mounted) setState(() => _stats = stats);
  }

  @override
  Widget build(BuildContext context) {
    final stats = _stats;
    String body;
    if (stats == null) {
      body = '统计中…';
    } else if (stats.isEmpty) {
      body = '读取统计失败。';
    } else if ((stats['traces'] as int) == 0) {
      body = '还没有带缓存统计的会话记录。';
    } else {
      final rate = ((stats['hit_rate'] as double) * 100).toStringAsFixed(1);
      const labels = {
        'first_request': '首次请求',
        'ttl_expired': '缓存过期',
        'tools_changed': '工具变化',
        'system_changed': '系统提示变化',
        'prefix_too_short': '前缀过短',
        'unknown': '其他',
      };
      final reasons = stats['miss_reasons'];
      var reasonLine = '';
      if (reasons is Map && reasons.isNotEmpty) {
        final parts = <String>[];
        for (final entry in reasons.entries) {
          final key = entry.key.toString();
          parts.add('${labels[key] ?? key}=${entry.value}');
        }
        reasonLine = '\n未命中归因: ${parts.join(' · ')}';
      }
      body = '最近 ${stats['traces']} 次会话 / ${stats['rounds']} 轮 LLM 调用\n'
          '命中 ${stats['cache_read']} · 写入 ${stats['cache_create']} · 未命中 ${stats['cache_fresh']}\n'
          '总命中率 $rate%$reasonLine';
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                '缓存命中率',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: SettingsTokens.body(context),
                ),
              ),
            ),
            TextButton(onPressed: _load, child: const Text('刷新')),
          ],
        ),
        const SizedBox(height: 4),
        SelectableText(
          body,
          style: TextStyle(fontSize: 13, height: 1.55, color: SettingsTokens.title(context)),
        ),
      ],
    );
  }
}
