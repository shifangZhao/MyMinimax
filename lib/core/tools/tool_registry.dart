/// 工具注册中心 — 所有工具定义的唯一来源
///
/// 消除 agent_engine / chat_repository / tool_executor 三处重复定义。
/// 每个工具包含 Anthropic schema、UI 元数据、风险评估基准值。
///
/// 支持两种工具来源:
/// - builtin: 内置核心工具
/// - mcp: 从 MCP 服务器动态发现的工具
///
/// 通过 ToolModule 接口实现声明式模块化注册。
library;

import '../../features/tools/domain/tool.dart';
import 'tool_module.dart';
import 'tool_groups.dart';
import 'tool_activation_state.dart';

enum ToolSource { builtin, mcp, browser }

class ToolRegistry {
  static final ToolRegistry _defaultInstance = ToolRegistry._();
  static ToolRegistry? _override;

  static ToolRegistry get instance => _override ?? _defaultInstance;

  /// Create a fresh instance for testing.
  static ToolRegistry createForTest() => ToolRegistry._();

  /// Override the singleton instance (for testing).
  static void setTestInstance(ToolRegistry v) => _override = v;

  /// Reset to the default singleton (for testing).
  static void reset() => _override = null;

  ToolRegistry._();

  final Map<String, ToolDefinition> _tools = {};
  final Map<String, ToolDefinition> _mcpTools = {};
  final List<ToolModule> _modules = [];
  final Set<String> _dynamicToolNames = {};

  // ── Modular Registration ──

  /// 注册一个声明式工具模块。
  /// 自动将模块中的所有定义加入 _tools，并注册分组归属。
  void registerModule(ToolModule module) {
    _modules.add(module);
    for (final def in module.definitions) {
      _tools[def.name] = def;
      if (module.isDynamic) {
        _dynamicToolNames.add(def.name);
      }
      // 兜底仍回落 basic：让工具保持可达（漏登记不该变成"工具消失"），
      // 但必须留下痕迹——basic 是每轮常驻组，静默变大等于白烧 token。
      // test/tool_group_assignments_test.dart 会把这里变成编译期之后的红灯。
      final assigned = module.groupAssignments[def.name];
      if (assigned == null) {
        ToolGroupRegistry.fallbackAssigned.add(def.name);
        print('[ToolGroup] 未登记组归属，回落 basic: ${def.name} (module=${module.name})');
      }
      ToolGroupRegistry.register(def.name, assigned ?? ToolGroup.basic);
    }
  }

  /// 移除所有动态模块（MCP、浏览器），用于重连/刷新场景。
  void clearDynamicModules() {
    for (final name in _dynamicToolNames) {
      _tools.remove(name);
      // MCP tools might also be in _mcpTools
      _mcpTools.remove(name);
    }
    _dynamicToolNames.clear();
    _modules.removeWhere((m) => m.isDynamic);
    _mcpTools.clear();
  }

  // ── Internal (backward compat) ──

  void _register(ToolDefinition def) {
    _tools[def.name] = def;
  }

  // ── Lookup ──

  ToolDefinition? getTool(String name) =>
      _tools[name] ?? _mcpTools[name];

  ToolDefinition getToolRequired(String name) => getTool(name)!;

  bool exists(String name) =>
      _tools.containsKey(name) ||
      _mcpTools.containsKey(name);

  List<ToolDefinition> get allTools =>
      [..._tools.values, ..._mcpTools.values];

  List<ToolDefinition> get builtinTools => _tools.values.toList();

  List<ToolDefinition> getToolsByCategory(ToolCategory category) =>
      allTools.where((t) => t.category == category).toList();

  // ── Schemas ──

  /// 全部工具的 Anthropic schema（含 MCP + 浏览器）。
  List<Map<String, dynamic>> get anthropicSchemas =>
      allTools
          .where((t) => t.isEnabled)
          .map((t) => t.toAnthropicSchema())
          .toList();

  /// 仅内置工具的 schema（不含 MCP、浏览器）。
  List<Map<String, dynamic>> get builtinSchemas =>
      _tools.values
          .where((t) => t.isEnabled)
          .map((t) => t.toAnthropicSchema())
          .toList();

  /// 根据当前工具激活状态返回可用工具的 Anthropic schema。
  /// [ToolGroup.basic] 总是包含，其他 group 按 [ToolActivationState.schemaGroups] 返回。
  ///
  /// 顺序：basic 按注册顺序在前，其余组按首次激活先后依次追加。schema 组只增不减，
  /// 停用一组不会缩短数组——tools 是缓存前缀最前端的一层，数组一变，断点之后的
  /// system 与整段历史都会一起失效。只有第一次激活新组时才会扩一次数组。
  List<Map<String, dynamic>> schemasForState([ToolActivationState? state]) {
    final groups = <ToolGroup>[
      ToolGroup.basic,
      ...?state?.schemaGroups,
    ];
    final schemas = <Map<String, dynamic>>[];
    final emitted = <String>{};
    for (final group in groups) {
      for (final tool in allTools) {
        if (!tool.isEnabled || emitted.contains(tool.name)) continue;
        if (ToolGroupRegistry.groupOf(tool.name) != group) continue;
        emitted.add(tool.name);
        schemas.add(tool.toAnthropicSchema());
      }
    }
    return schemas;
  }

  // ── Activation ──

  /// 解析 activate_tools 参数并返回新的激活状态 + 回执。
  /// - [] 或 null → 重置为 basic only
  /// - ["trend"] → 添加 trend 组
  /// - ["-trend"] → 移除 trend 组
  /// 非 basic 组同时最多 [ToolActivationState.maxGroups] 个，超出部分放进 overflow
  /// 并且不生效——必须由模型显式停用一组后重试，避免"全开"退化回全量暴露。
  ActivationOutcome processActivateTools(
      List<dynamic>? args, ToolActivationState currentState) {
    final added = <String>[];
    final removed = <String>[];
    final unknown = <String>[];
    final overflow = <String>[];

    if (args == null || args.isEmpty) {
      // 只重置可执行组；schema 组保留，避免 tools 数组缩短导致缓存整段失效。
      return ActivationOutcome(
        state: ToolActivationState(schemaGroups: currentState.schemaGroups),
        removed: currentState.activeGroupLabels,
      );
    }

    final next = ToolActivationState(
      groups: currentState.activeGroups,
      schemaGroups: currentState.schemaGroups,
    );

    // 先处理停用，再处理启用：同一条消息里 "[-map","phone"] 这类组合才符合直觉
    for (final raw in args) {
      if (raw is! String) continue;
      if (!raw.startsWith('-')) continue;
      final group = ToolGroupName.fromString(raw.substring(1));
      if (group == null || group == ToolGroup.basic) {
        unknown.add(raw);
        continue;
      }
      if (next.activeGroups.contains(group)) {
        next.removeGroups({group});
        removed.add(group.label);
      }
    }

    for (final raw in args) {
      if (raw is! String || raw.startsWith('-')) continue;
      final group = ToolGroupName.fromString(raw);
      if (group == null || group == ToolGroup.basic) {
        unknown.add(raw);
        continue;
      }
      if (next.activeGroups.contains(group)) continue;
      if (next.activeGroups.length >= ToolActivationState.maxGroups) {
        overflow.add(group.label);
        continue;
      }
      next.addGroups({group});
      added.add(group.label);
    }

    return ActivationOutcome(
      state: next,
      added: added,
      removed: removed,
      unknown: unknown,
      overflow: overflow,
    );
  }

  // ── MCP ──

  /// 批量注入 MCP 发现的工具。
  /// 内部委托给 registerModule(McpToolModule)，统一走模块化路径。
  void injectMcpTools(List<Map<String, dynamic>> schemas) {
    _mcpTools.clear();
    // Remove old MCP dynamic tools
    _dynamicToolNames.removeWhere((n) => _mcpTools.containsKey(n));
    _tools.removeWhere((_, def) => def.source == ToolSource.mcp);
    _modules.removeWhere((m) => m.name == 'mcp');

    // Build ToolDefinitions and register via module
    final defs = <ToolDefinition>[];
    for (final schema in schemas) {
      final name = schema['name'] as String;
      final def = ToolDefinition(
        name: name,
        description: schema['description'] as String? ?? '',
        category: ToolCategory.custom,
        inputSchema: schema['input_schema'] as Map<String, dynamic>? ?? {},
        baseRisk: 0.08,
        tags: ['mcp'],
        source: ToolSource.mcp,
      );
      _mcpTools[name] = def;
      defs.add(def);
    }
    if (defs.isNotEmpty) {
      for (final def in defs) {
        _tools[def.name] = def;
        _dynamicToolNames.add(def.name);
        ToolGroupRegistry.register(def.name, ToolGroup.mcp);
      }
    }
  }

  void clearMcpTools() => _mcpTools.clear();

  int get mcpToolCount => _mcpTools.length;
  int get builtinToolCount => _tools.length;
  int get totalToolCount => _tools.length + _mcpTools.length;

  // ── Backward Compat ──

  /// 批量注册工具定义（旧 API，内部使用）。
  void registerAll(List<ToolDefinition> definitions) {
    for (final def in definitions) {
      _tools[def.name] = def;
    }
  }

  // ── Init ──

  void init() {
    registerModule(_CoreTools());
  }

  // ── UI ──

  List<Tool> toToolModels() =>
      allTools.map((t) => t.toToolModel()).toList();

  void setEnabled(String name, bool enabled) {
    final tool = getTool(name);
    if (tool != null) tool.isEnabled = enabled;
  }
}

// ────────────────────────────────────────────
// CoreTools — 核心内置工具（basic + file + generation）
// ────────────────────────────────────────────

class _CoreTools implements ToolModule {
  @override
  String get name => 'core';

  @override
  bool get isDynamic => false;

  @override
  Map<String, ToolGroup> get groupAssignments => _groupMap;

  static final Map<String, ToolGroup> _groupMap = _buildGroupMap();

  static Map<String, ToolGroup> _buildGroupMap() {
    final m = <String, ToolGroup>{};

    // basic group
    const basic = [
      'getCurrentTime', 'getWeather', 'ask',
      'fetchUrl',
      'activate_tools',
      'city_policy_lookup',
      'skill_load', 'skill_unload',
    ];
    for (final t in basic) {
      m[t] = ToolGroup.basic;
    }

    // file group
    const file = [
      'readFile', 'writeFile', 'updateFile', 'deleteFile',
      'listFiles', 'moveFile', 'mkdir', 'appendFile',
      'grep', 'glob', 'python_run', 'python_session',
      // document generation
      'generateDocx', 'generateXlsx', 'generatePptx',
      'generatePdf',
      'document_inspect', 'document_read', 'document_patch',
      'ocr_image',
    ];
    for (final t in file) {
      m[t] = ToolGroup.file;
    }

    return m;
  }

  @override
  List<ToolDefinition> get definitions => [
        // ── Time ──
        ToolDefinition(
          name: 'getCurrentTime',
          description: '获取当前日期时间、星期、时区、Unix时间戳。用于需要精确时间戳的场景。',
          category: ToolCategory.system,
          baseRisk: 0.0,
          inputSchema: {
            'type': 'object',
            'properties': {
              'timezone': {
                'type': 'string',
                'description': '时区，如 Asia/Shanghai, America/New_York。默认自动检测设备时区',
              },
            },
            'required': [],
          },
        ),

        // ── Weather ──
        ToolDefinition(
          name: 'getWeather',
          description: '查询指定城市当前天气或未来天气预报。返回温度、天气状况、湿度、风力风向、体感温度。'
              '不传 city 时自动使用设备定位（GPS，失败回落 IP），用户没提城市就直接查，不要反问地址。',
          category: ToolCategory.search,
          baseRisk: 0.02,
          tags: ['network'],
          inputSchema: {
            'type': 'object',
            'properties': {
              'city': {
                'type': 'string',
                'description': '城市名，如"北京"、"上海"、"杭州"。支持区县级城市；可选，不传时自动定位当前城市',
              },
              'forecastDays': {
                'type': 'integer',
                'description': '预报天数，1=今天，3=今明后三天（默认），7=七天',
              },
            },
            'required': [],
          },
        ),

        // ── System ──
        ToolDefinition(
          name: 'ask',
          description: '需要用户二选一或多选决策时弹窗询问。用于：多个可行方案需要用户选择、'
              '操作前需确认偏好、信息不足需要用户补充但不想中断对话流程。'
              '不要用于简单的"是否继续"——那应该直接执行并汇报。',
          category: ToolCategory.system,
          baseRisk: 0.0,
          inputSchema: {
            'type': 'object',
            'properties': {
              'question': {'type': 'string', 'description': '询问的问题，要具体明确'},
              'options': {
                'type': 'string',
                'description': '可选项，逗号分隔。如 "方案A, 方案B, 方案C"',
              },
            },
            'required': ['question'],
          },
        ),

        // ── activate_tools ──
        ToolDefinition(
          name: 'activate_tools',
          description:
              '按需激活工具组，控制当前可调用的工具范围。\n'
              'basic 组（时间/天气/网页抓取/询问用户/工具激活/技能加载）始终可用无需激活。\n'
              '可选组：map(地图导航)、file(文件读写与文档生成/Python)、phone(通讯录/日历/提醒任务/短信/电话/定位)、'
              'generation(设计稿生成)、trend(热搜)、mcp(外部服务器工具)。\n'
              '用法：["map"]激活地图组；["-map"]停止调用地图组；[]重置为仅 basic。\n'
              '激活过的组，工具定义会保留在列表中以维持提示词缓存；停用后调用会返回 tool_not_active，'
              '重新激活即可继续使用。\n'
              '典型场景：用户要求导航 → 先 activate_tools(["map"])；用户说要发短信或设提醒 → activate_tools(["phone"])；'
              '要读写文件或跑脚本 → activate_tools(["file"])。',
          category: ToolCategory.system,
          baseRisk: 0.02,
          tags: ['meta'],
          inputSchema: {
            'type': 'object',
            'properties': {
              'tool_groups': {
                'type': 'array',
                'items': {'type': 'string'},
                'description':
                    '要激活的工具组名列表。+前缀/无前缀=激活，-前缀=停用。空数组=重置为仅 basic。',
              },
            },
            'required': ['tool_groups'],
          },
        ),

        // ── Skill 管理 ──
        ToolDefinition(
          name: 'skill_load',
          description: '加载指定的专业能力模块。当你需要某个领域专业知识时调用。'
              '加载后该 Skill 的完整工作流程和工具指引会注入上下文。'
              '调用此工具前请先检查当前 system prompt 开头的「可用专业能力模块」目录，确认 skill 名称。',
          category: ToolCategory.system,
          baseRisk: 0.01,
          tags: ['meta', 'skill'],
          inputSchema: {
            'type': 'object',
            'properties': {
              'skill_name': {
                'type': 'string',
                'description': '要加载的技能名称，来自目录列表',
              },
            },
            'required': ['skill_name'],
          },
        ),
        ToolDefinition(
          name: 'skill_unload',
          description: '卸载不再需要的专业能力模块以节省上下文空间。',
          category: ToolCategory.system,
          baseRisk: 0.0,
          tags: ['meta', 'skill'],
          inputSchema: {
            'type': 'object',
            'properties': {
              'skill_name': {
                'type': 'string',
                'description': '要卸载的技能名称',
              },
            },
            'required': ['skill_name'],
          },
        ),

        // ── File Operations ──
        ToolDefinition(
          name: 'readFile',
          description: '读取普通文本/代码文件。DOCX/XLSX/PPTX 请改用 document_inspect / document_read。',
          category: ToolCategory.file,
          baseRisk: 0.05,
          inputSchema: {
            'type': 'object',
            'properties': {
              'path': {
                'type': 'string',
                'description': '文件路径（基于工作目录根地址，如 test.txt 或 docs/readme.md）',
              },
            },
            'required': ['path'],
          },
        ),
        ToolDefinition(
          name: 'document_inspect',
          description: '读取 DOCX/XLSX/PPTX 的结构索引，返回可定位的节点 ID：'
              'DOCX 段落 p0/p1…、表格 t0.r1.c2；XLSX 工作表与单元格 Sheet1!B2；'
              'PPTX 幻灯片与形状 s2.sh5。只读，不改文件。',
          category: ToolCategory.file,
          baseRisk: 0.05,
          tags: ['file', 'document', 'read'],
          inputSchema: {
            'type': 'object',
            'properties': {
              'path': {
                'type': 'string',
                'description': '文档路径（工作区相对路径）',
              },
            },
            'required': ['path'],
          },
        ),
        ToolDefinition(
          name: 'document_read',
          description: '读取 DOCX/XLSX/PPTX 的正文。传 target 只读指定节点，'
              '不传则读整份文档。XLSX 的 target 可以是单元格 Sheet1!B2 或区域 Sheet1!A1:C5。',
          category: ToolCategory.file,
          baseRisk: 0.05,
          tags: ['file', 'document', 'read'],
          inputSchema: {
            'type': 'object',
            'properties': {
              'path': {
                'type': 'string',
                'description': '文档路径（工作区相对路径）',
              },
              'target': {
                'type': 'string',
                'description': '可选节点 ID，如 p3、t0.r1.c2、Sheet1!B2、s2.sh5',
              },
            },
            'required': ['path'],
          },
        ),
        ToolDefinition(
          name: 'document_patch',
          description: '对 DOCX/XLSX/PPTX 做节点级原位修改：只改目标 XML 节点，'
              '图片、样式、页眉页脚、公式、图表等其他内容原样保留。'
              'DOCX 支持 replace_text/set_text/set_table_cell/insert_paragraph_after/delete_paragraph；'
              'XLSX 支持 set_cell/set_range；PPTX 支持 set_slide_text/set_notes。'
              '先用 document_inspect 拿 target。',
          category: ToolCategory.file,
          baseRisk: 0.15,
          tags: ['file', 'document', 'edit'],
          inputSchema: {
            'type': 'object',
            'properties': {
              'path': {
                'type': 'string',
                'description': '文档路径（工作区相对路径）',
              },
              'operations': {
                'type': 'array',
                'description': '操作数组。示例：'
                    'DOCX [{"op":"replace_text","target":"p3","old":"旧文本","new":"新文本"}]；'
                    'XLSX [{"op":"set_cell","target":"Sheet1!B2","value":"新值"}]；'
                    'PPTX [{"op":"set_slide_text","target":"s2.sh5","text":"新文本"}]',
                'items': {'type': 'object'},
              },
            },
            'required': ['path', 'operations'],
          },
        ),
        ToolDefinition(
          name: 'ocr_image',
          description: '对图片/截图做离线 OCR，返回识别到的文字。'
              '这是视觉能力之外的备用工具：模型看不清图片文字、'
              '或需要精确提取/复制原文时再调用；正常看图优先用模型自身视觉。',
          category: ToolCategory.file,
          baseRisk: 0.05,
          tags: ['file', 'ocr', 'image'],
          inputSchema: {
            'type': 'object',
            'properties': {
              'path': {
                'type': 'string',
                'description': '图片路径（工作区相对路径，如 screenshot.png）',
              },
            },
            'required': ['path'],
          },
        ),
        ToolDefinition(
          name: 'writeFile',
          description: '创建或覆盖写入文件',
          category: ToolCategory.file,
          baseRisk: 0.15,
          requiresConfirmation: true,
          inputSchema: {
            'type': 'object',
            'properties': {
              'path': {
                'type': 'string',
                'description': '文件路径（基于工作目录根地址，如 test.txt 或 docs/readme.md）',
              },
              'content': {'type': 'string', 'description': '文件内容'},
            },
            'required': ['path', 'content'],
          },
        ),
        ToolDefinition(
          name: 'updateFile',
          description: '替换文件中的指定文本',
          category: ToolCategory.file,
          baseRisk: 0.10,
          inputSchema: {
            'type': 'object',
            'properties': {
              'path': {
                'type': 'string',
                'description': '文件路径（基于工作目录根地址，如 test.txt 或 docs/readme.md）',
              },
              'old_str': {'type': 'string', 'description': '要替换的原文本'},
              'new_str': {'type': 'string', 'description': '替换后的新文本'},
            },
            'required': ['path', 'old_str', 'new_str'],
          },
        ),
        ToolDefinition(
          name: 'deleteFile',
          description: '删除文件或目录（移至回收站）',
          category: ToolCategory.file,
          baseRisk: 0.25,
          requiresConfirmation: true,
          tags: ['destructive'],
          inputSchema: {
            'type': 'object',
            'properties': {
              'path': {
                'type': 'string',
                'description': '路径（基于工作目录根地址，如 test.txt 或 docs/）',
              },
            },
            'required': ['path'],
          },
        ),
        ToolDefinition(
          name: 'listFiles',
          description: '列出目录中所有文件',
          category: ToolCategory.file,
          baseRisk: 0.02,
          inputSchema: {
            'type': 'object',
            'properties': {
              'path': {
                'type': 'string',
                'description': '目录路径（基于工作目录根地址）',
              },
            },
            'required': ['path'],
          },
        ),
        ToolDefinition(
          name: 'moveFile',
          description: '移动或重命名文件/目录',
          category: ToolCategory.file,
          baseRisk: 0.12,
          inputSchema: {
            'type': 'object',
            'properties': {
              'source': {
                'type': 'string',
                'description': '源路径（基于工作目录根地址）',
              },
              'destination': {
                'type': 'string',
                'description': '目标路径（基于工作目录根地址）',
              },
            },
            'required': ['source', 'destination'],
          },
        ),
        ToolDefinition(
          name: 'mkdir',
          description: '创建新目录（自动创建父目录）',
          category: ToolCategory.file,
          baseRisk: 0.03,
          inputSchema: {
            'type': 'object',
            'properties': {
              'path': {
                'type': 'string',
                'description': '目录路径（基于工作目录根地址，如 new_folder）',
              },
            },
            'required': ['path'],
          },
        ),
        ToolDefinition(
          name: 'appendFile',
          description: '在文件末尾追加内容',
          category: ToolCategory.file,
          baseRisk: 0.08,
          inputSchema: {
            'type': 'object',
            'properties': {
              'path': {
                'type': 'string',
                'description': '文件路径（基于工作目录根地址，如 test.txt 或 docs/readme.md）',
              },
              'content': {'type': 'string', 'description': '追加的内容'},
            },
            'required': ['path', 'content'],
          },
        ),
        ToolDefinition(
          name: 'grep',
          description: '按正则表达式搜索文件内容，返回匹配行及行号',
          category: ToolCategory.search,
          baseRisk: 0.05,
          inputSchema: {
            'type': 'object',
            'properties': {
              'pattern': {
                'type': 'string',
                'description': '搜索的正则表达式',
              },
              'path': {
                'type': 'string',
                'description': '搜索的目录路径（基于工作目录根地址，不传则为根目录）',
              },
              'include': {
                'type': 'string',
                'description': '文件名过滤 glob，如 *.dart',
              },
            },
            'required': ['pattern'],
          },
        ),
        ToolDefinition(
          name: 'glob',
          description: '按文件名模式匹配查找文件，返回匹配的文件路径列表',
          category: ToolCategory.file,
          baseRisk: 0.02,
          inputSchema: {
            'type': 'object',
            'properties': {
              'pattern': {
                'type': 'string',
                'description': '文件名匹配模式，如 **/*.dart 或 *.json',
              },
              'path': {
                'type': 'string',
                'description': '搜索的目录路径（基于工作目录根地址，不传则为根目录）',
              },
            },
            'required': ['pattern'],
          },
        ),

        // ── Document Generation ──
        ToolDefinition(
          name: 'generateDocx',
          description: '生成 Word 文档（.docx）。支持标题、正文、表格、图片、页眉页脚、页码、目录等。'
              '传入 Markdown 内容自动转换为 Word 格式。',
          category: ToolCategory.file,
          baseRisk: 0.08,
          tags: ['file', 'generation'],
          inputSchema: {
            'type': 'object',
            'properties': {
              'content': {
                'type': 'string',
                'description': 'Markdown 格式的文档内容',
              },
              'outputPath': {
                'type': 'string',
                'description': '输出文件路径，如 output.docx（可选，默认自动命名）',
              },
              'overwrite': {
                'type': 'boolean',
                'description': '目标文件已存在时是否整份覆盖，默认 false。'
                    '编辑已有文档请用 document_patch，不要用生成器覆盖。',
              },
              'title': {'type': 'string', 'description': '文档标题（可选）'},
            },
            'required': ['content'],
          },
        ),
        ToolDefinition(
          name: 'generateXlsx',
          description:
              '生成 Excel 电子表格（.xlsx）。支持多 Sheet、公式、数据验证、条件格式、图表、筛选、冻结窗格等。'
              '每个 sheet 对象需包含 name(工作表名) 和 data(二维数组或 CSV 字符串)。',
          category: ToolCategory.file,
          baseRisk: 0.08,
          tags: ['file', 'generation'],
          inputSchema: {
            'type': 'object',
            'properties': {
              'sheets': {
                'type': 'array',
                'description': 'Sheet 定义列表。每项格式: {"name": "Sheet名", "data": [["A1","B1"],["A2","B2"]]}',
                'items': {'type': 'object'},
              },
              'outputPath': {
                'type': 'string',
                'description': '输出文件路径（可选）',
              },
              'overwrite': {
                'type': 'boolean',
                'description': '目标文件已存在时是否整份覆盖，默认 false。'
                    '编辑已有文档请用 document_patch，不要用生成器覆盖。',
              },
            },
            'required': ['sheets'],
          },
        ),
        ToolDefinition(
          name: 'generatePptx',
          description:
              '生成 PowerPoint 演示文稿（.pptx）。支持多种布局、图片、图表、SmartArt、动画、演讲者备注。',
          category: ToolCategory.file,
          baseRisk: 0.08,
          tags: ['file', 'generation'],
          inputSchema: {
            'type': 'object',
            'properties': {
              'slides': {
                'type': 'array',
                'description': '幻灯片内容列表，每项为 Markdown 字符串',
                'items': {'type': 'string'},
              },
              'outputPath': {
                'type': 'string',
                'description': '输出文件路径（可选）',
              },
              'overwrite': {
                'type': 'boolean',
                'description': '目标文件已存在时是否整份覆盖，默认 false。'
                    '编辑已有文档请用 document_patch，不要用生成器覆盖。',
              },
              'title': {'type': 'string', 'description': '演示文稿标题（可选）'},
            },
            'required': ['slides'],
          },
        ),
        ToolDefinition(
          name: 'generatePdf',
          description:
              '生成 PDF 文档。支持 Markdown→PDF、HTML→PDF。自动处理中文、分页、页眉页脚、页码。',
          category: ToolCategory.file,
          baseRisk: 0.08,
          tags: ['file', 'generation'],
          inputSchema: {
            'type': 'object',
            'properties': {
              'content': {
                'type': 'string',
                'description': 'Markdown 或 HTML 内容',
              },
              'format': {
                'type': 'string',
                'enum': ['markdown', 'html'],
                'description': '内容格式，默认 markdown',
              },
              'outputPath': {
                'type': 'string',
                'description': '输出文件路径（可选）',
              },
              'overwrite': {
                'type': 'boolean',
                'description': '目标文件已存在时是否整份覆盖，默认 false。'
                    '编辑已有文档请用 document_patch，不要用生成器覆盖。',
              },
              'title': {'type': 'string', 'description': '文档标题（可选）'},
            },
            'required': ['content'],
          },
        ),
        ToolDefinition(
          name: 'python_run',
          description: '一次性执行一段 Python 3 代码（等价 `python -c`，内嵌 CPython 非模拟）。'
              '可用标准库 + requests + beautifulsoup4；不能 pip install，没有 numpy/pandas。'
              '执行前会把工作区镜像到沙箱（跳过 .git、单文件 >20MB、单目录 >500 文件），'
              '代码里可直接用相对路径读写工作区文件；files 仅用于额外指定未同步的大文件。'
              '新增/修改的文件执行后回写工作区，删除不回写。'
              '超时默认 60 秒、最大 300 秒；输出超过 200KB 会截断并标记。'
              '要保留变量、连续多步执行，请改用 python_session（action=start 开会话，再 action=exec）。',
          category: ToolCategory.file,
          baseRisk: 0.45,
          requiresConfirmation: true,
          tags: ['python', 'code'],
          inputSchema: {
            'type': 'object',
            'properties': {
              'code': {
                'type': 'string',
                'description': '要执行的 Python 源码。用 print 输出结果；异常会回传 traceback。',
              },
              'files': {
                'type': 'array',
                'items': {'type': 'string'},
                'description': '可选：额外带进沙箱的工作区文件（相对路径）。工作区已镜像，通常不需要。',
              },
              'outputDir': {
                'type': 'string',
                'description': '可选：把新产物统一放进该目录；留空则按原相对路径写回工作区。',
              },
              'timeoutMs': {
                'type': 'integer',
                'description': '超时毫秒数，默认 60000，最大 300000',
              },
            },
            'required': ['code'],
          },
        ),
        ToolDefinition(
          name: 'python_session',
          description: '持久 Python 会话（等价在电脑上开一个终端），通过 action 切换操作：'
              'start 开会话并镜像工作区；exec 在该会话里执行代码（变量/导入/cwd 延续），'
              '结束后增量回写文件；status 拉增量输出（offset 续拉，waitMs>0 会等命令结束，最多 30 秒）；'
              'stop 等价 Ctrl-C；list 列出所有会话；close 做最终同步并关闭会话释放资源。'
              '长时间任务用它，不要用 python_run；exec 超时未结束会返回 running，'
              '之后用一次 status 等结果，不要连环轮询。',
          category: ToolCategory.file,
          baseRisk: 0.45,
          requiresConfirmation: true,
          tags: ['python', 'terminal', 'session'],
          inputSchema: {
            'type': 'object',
            'properties': {
              'action': {
                'type': 'string',
                'enum': ['start', 'exec', 'status', 'stop', 'list', 'close'],
                'description': '要执行的操作',
              },
              'name': {'type': 'string', 'description': 'start 时的会话名字，便于区分，默认 python'},
              'session': {'type': 'string', 'description': 'start 返回的会话 id（exec/status/stop/close 必填）'},
              'code': {'type': 'string', 'description': 'exec 时要执行的 Python 代码'},
              'waitMs': {
                'type': 'integer',
                'description': 'exec 默认 10000、status 默认 0（上限 30000）：最多等待多久再返回',
              },
              'offset': {'type': 'integer', 'description': 'status 时上次返回的 offset，首次传 0'},
              'timeoutMs': {
                'type': 'integer',
                'description': 'exec 的总超时毫秒数，0 表示不超时（默认 0，适合常驻服务）',
              },
            },
            'required': ['action'],
          },
        ),

        // ── Web Search ──
        ToolDefinition(
          name: 'fetchUrl',
          description: '抓取网页内容。自动渲染 JavaScript 页面后返回 HTML/文本。'
              '支持多层提取：HTTP 直取 → SPA 渲染 → 浏览器渲染。',
          category: ToolCategory.search,
          baseRisk: 0.08,
          tags: ['network'],
          inputSchema: {
            'type': 'object',
            'properties': {
              'url': {'type': 'string', 'description': '网页URL'},
            },
            'required': ['url'],
          },
        ),
      ];
}

// ────────────────────────────────────────────
// ToolDefinition
// ────────────────────────────────────────────

class ToolDefinition {
  final String name;
  final String description;
  final ToolCategory category;
  final Map<String, dynamic> inputSchema;
  final double baseRisk;

  /// 无论风险评分如何，始终需用户确认
  final bool requiresConfirmation;

  /// 额外标签（如 "destructive", "network", "mcp"）
  final List<String> tags;

  /// 工具来源
  ToolSource source;

  bool isEnabled;

  bool get isMcp => source == ToolSource.mcp || tags.contains('mcp');
  bool get isBrowser => source == ToolSource.browser || tags.contains('browser');

  ToolDefinition({
    required this.name,
    required this.description,
    required this.category,
    required this.inputSchema,
    this.baseRisk = 0.05,
    this.requiresConfirmation = false,
    this.tags = const [],
    this.source = ToolSource.builtin,
    this.isEnabled = true,
  });

  /// 转为 Anthropic Messages API 工具格式
  Map<String, dynamic> toAnthropicSchema() => {
        'name': name,
        'description': description,
        'input_schema': inputSchema,
      };

  /// 转为 UI Tool 模型
  Tool toToolModel() => Tool(
        name: name,
        description: description,
        category: category,
        isEnabled: isEnabled,
      );
}


/// activate_tools 的处理回执：新状态 + 本次生效/被拒的组，用于回给模型的可读文本。
class ActivationOutcome {
  const ActivationOutcome({
    required this.state,
    this.added = const [],
    this.removed = const [],
    this.unknown = const [],
    this.overflow = const [],
  });

  final ToolActivationState state;
  final List<String> added;
  final List<String> removed;
  final List<String> unknown;

  /// 因为同时激活组数达到上限而被拒绝的组
  final List<String> overflow;

  /// 面向模型的 tool_result 文本：说明生效了什么、什么没生效、下一步怎么做。
  String describe() {
    final buf = StringBuffer();
    if (added.isEmpty && removed.isEmpty && overflow.isEmpty && unknown.isEmpty) {
      buf.writeln('工具组已重置：仅 basic 组可执行（已激活过的组定义仍保留在工具列表中）。');
    } else {
      if (added.isNotEmpty) buf.writeln('已激活：${added.join(', ')}。');
      if (removed.isNotEmpty) {
        buf.writeln('已停用：${removed.join(', ')}（工具定义仍留在列表中，调用前需重新激活）。');
      }
      if (unknown.isNotEmpty) {
        buf.writeln('未识别的组名：${unknown.join(', ')}（忽略），可用组：'
            '${ToolGroup.values.where((g) => g != ToolGroup.basic).map((g) => g.label).join(', ')}。');
      }
      if (overflow.isNotEmpty) {
        buf.writeln('已达同时激活上限（${ToolActivationState.maxGroups} 组），'
            '${overflow.join(', ')} 未激活。先 activate_tools(["-某组"]) 停用一个再重试。');
      }
    }
    if (added.isNotEmpty) {
      buf.writeln('提示：首次激活某组会扩大 tools 数组，本轮 tools→system→历史会重新写入一次缓存；'
          '停用不会缩短数组，也不产生缓存失效。');
    }
    buf.write(state.describe());
    return buf.toString().trim();
  }

  @override
  String toString() =>
      'ActivationOutcome(added:$added, removed:$removed, unknown:$unknown, overflow:$overflow)';
}
