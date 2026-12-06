/// 工具组定义 — 所有工具按功能分类，模型通过 activate_tools 按需激活。
library;

enum ToolGroup {
  basic,
  map,
  file,
  phone,
  trend,
  mcp,
}

extension ToolGroupName on ToolGroup {
  String get label {
    switch (this) {
      case ToolGroup.basic:
        return 'basic';
      case ToolGroup.map:
        return 'map';
      case ToolGroup.file:
        return 'file';
      case ToolGroup.phone:
        return 'phone';
      case ToolGroup.trend:
        return 'trend';
      case ToolGroup.mcp:
        return 'mcp';
    }
  }

  String get description {
    switch (this) {
      case ToolGroup.basic:
        return '基础工具：时间、天气、搜索、定位、询问用户';
      case ToolGroup.map:
        return '地图工具：地点搜索、路线规划（驾车/公交/步行/骑行）、实时路况、行政区划';
      case ToolGroup.file:
        return '文件工具：文件读写、目录操作、文档转换、表格生成、索引检索';
      case ToolGroup.phone:
        return '手机原生工具：通讯录、日历、提醒任务、短信、电话、定位、通知、屏幕截图';
      case ToolGroup.trend:
        return '热搜工具：各平台实时热搜榜单';
      case ToolGroup.mcp:
        return 'MCP工具：来自外部 MCP 服务器的动态工具';
    }
  }

  /// 静态工具组名→组的映射（由 tool_registry 填充）
  static ToolGroup? fromString(String s) {
    for (final g in ToolGroup.values) {
      if (g.label == s) return g;
    }
    return null;
  }
}

/// 工具名 → 所属组
class ToolGroupRegistry {
  static final Map<String, ToolGroup> _map = {};

  /// 注册时没在模块 groupAssignments 里显式声明、靠兜底落进 basic 的工具。
  /// 正常应为空；出现即为"漏登记"或"登记行被误删"，单测会因此变红。
  static final Set<String> fallbackAssigned = {};

  static void register(String toolName, ToolGroup group) {
    _map[toolName] = group;
  }

  static ToolGroup? groupOf(String toolName) => _map[toolName];

  static Set<String> toolNamesInGroup(ToolGroup group) =>
      _map.entries.where((e) => e.value == group).map((e) => e.key).toSet();

  static Set<String> toolNamesInGroups(Set<ToolGroup> groups) {
    final names = <String>{};
    for (final entry in _map.entries) {
      if (groups.contains(entry.value)) names.add(entry.key);
    }
    return names;
  }

  static Set<ToolGroup> groupsForToolNames(Set<String> names) {
    final groups = <ToolGroup>{};
    for (final name in names) {
      final g = _map[name];
      if (g != null) groups.add(g);
    }
    return groups;
  }

  static List<String> get allToolNames => _map.keys.toList();
}
