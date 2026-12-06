import 'tool_groups.dart';

/// Per-conversation tool activation state.
///
/// 两层集合，职责不同：
/// - [activeGroups]：可执行组。`activate_tools` 的 +/- 直接改这一层，
///   执行器据此返回 tool_not_active。
/// - [schemaGroups]：tools 数组里出现的组。会话内只增不减，按首次激活先后排列。
///
/// 为什么拆开：tools 是提示词缓存前缀的最前端一层，数组一变，
/// tools→system→整段历史都会重新写入缓存。若停用一组就缩短 schema，
/// 模型来回切换分组时每轮都会整段重算。所以 schema 组固定为"首次激活过的组"，
/// 停用只影响执行，不再触发缓存失效；只有第一次激活新组时才扩一次数组。
class ToolActivationState {
  ToolActivationState({
    Set<ToolGroup>? groups,
    Iterable<ToolGroup>? schemaGroups,
  }) {
    if (schemaGroups != null) _pinAll(schemaGroups);
    if (groups != null) addGroups(groups);
  }

  /// 同时可激活的非 basic 组上限。超过后 schema 体积会重新逼近全量暴露。
  static const int maxGroups = 3;

  /// 可执行组，按激活先后排列。
  final List<ToolGroup> _activeGroups = [];

  /// tools 数组覆盖的组，按首次激活先后排列，只增不减。
  final List<ToolGroup> _schemaGroups = [];

  /// Currently active groups (basic is implied, always active)
  Set<ToolGroup> get activeGroups => Set.unmodifiable(_activeGroups);

  /// tools 数组的组顺序（供 schemasForState 追加式拼接）。
  List<ToolGroup> get schemaGroups => List.unmodifiable(_schemaGroups);

  bool get hasActiveGroups => true; // basic is always available

  void _pin(ToolGroup group) {
    if (group == ToolGroup.basic || _schemaGroups.contains(group)) return;
    _schemaGroups.add(group);
  }

  void _pinAll(Iterable<ToolGroup> groups) => groups.forEach(_pin);

  void addGroups(Set<ToolGroup> groups) {
    for (final group in groups) {
      if (group == ToolGroup.basic) continue;
      _pin(group);
      if (_activeGroups.contains(group)) continue;
      _activeGroups.add(group);
    }
  }

  /// 停用：只从可执行组里移除，schema 组保留，tools 数组不变。
  void removeGroups(Set<ToolGroup> groups) =>
      _activeGroups.removeWhere(groups.contains);

  /// Replace current active groups with [groups]. Used for reset (empty set).
  void activate(Set<ToolGroup> groups) {
    _activeGroups.clear();
    addGroups(groups);
  }

  /// Get tool names that should currently be available.
  /// basic group tools are always included.
  Set<String> get activeToolNames {
    final names = ToolGroupRegistry.toolNamesInGroup(ToolGroup.basic);
    names.addAll(ToolGroupRegistry.toolNamesInGroups(activeGroups));
    return names;
  }

  bool isToolActive(String toolName) {
    final group = ToolGroupRegistry.groupOf(toolName);
    if (group == null) return false;
    if (group == ToolGroup.basic) return true;
    return _activeGroups.contains(group);
  }

  static Set<ToolGroup> inferGroups(Set<String> toolNames) {
    return ToolGroupRegistry.groupsForToolNames(toolNames);
  }

  /// 执行层重置：清空可执行组，schema 组保留以维持缓存。
  /// 需要彻底清空（会话删除等）时由 [ToolActivationStore.forget] 丢弃整个状态。
  void reset() => _activeGroups.clear();

  /// 已激活的非 basic 组名（稳定排序，用于提示）。
  List<String> get activeGroupLabels =>
      _activeGroups.map((g) => g.label).toList()..sort();

  /// tools 数组覆盖的组名（按首次激活先后）。
  List<String> get schemaGroupLabels =>
      _schemaGroups.map((g) => g.label).toList();

  /// 落库格式：`a:可执行组;s:schema组`。空串表示只激活过 basic。
  /// 两段都按原顺序落库，否则重启后 tools 数组顺序变化会让缓存前缀整体失效。
  String encode() {
    if (_schemaGroups.isEmpty) return '';
    final active = _activeGroups.map((g) => g.label).join(',');
    final schema = _schemaGroups.map((g) => g.label).join(',');
    return 'a:$active;s:$schema';
  }

  /// 反序列化：不认识/已删除的组名直接忽略，不抛错。
  /// 旧格式（只有一段组名列表）视为可执行组与 schema 组相同。
  static ToolActivationState decode(String? raw) {
    final text = raw?.trim() ?? '';
    if (text.isEmpty) return ToolActivationState();

    if (text.contains('s:')) {
      Set<ToolGroup>? schema;
      Set<ToolGroup>? active;
      for (final part in text.split(';')) {
        final idx = part.indexOf(':');
        if (idx < 0) continue;
        switch (part.substring(0, idx).trim()) {
          case 'a':
            active = _parseLabels(part.substring(idx + 1));
          case 's':
            schema = _parseLabels(part.substring(idx + 1));
        }
      }
      // active 里的组一定也在 schema 里，先按 schema 顺序固定数组。
      return ToolActivationState(
        schemaGroups: schema,
        groups: active,
      );
    }

    // 旧格式：单列表 = 可执行组 = schema 组
    return ToolActivationState(groups: _parseLabels(text));
  }

  static Set<ToolGroup> _parseLabels(String raw) {
    final groups = <ToolGroup>{};
    for (final part in raw.split(',')) {
      final group = ToolGroupName.fromString(part.trim());
      if (group != null && group != ToolGroup.basic) {
        groups.add(group);
      }
    }
    return groups;
  }

  /// 面向模型的自然语言描述：哪些组可执行、共多少个工具可调用。
  String describe() {
    final labels = activeGroupLabels;
    if (labels.isEmpty) {
      return '当前仅 basic 组可执行（共 ${activeToolNames.length} 个工具）。';
    }
    return '当前已激活：${labels.join(', ')}（合计 ${activeToolNames.length} 个工具可调用）。';
  }

  @override
  String toString() =>
      'ToolActivationState(active=${activeGroupLabels.join('|')} '
      'schema=${schemaGroupLabels.join('|')})';
}
