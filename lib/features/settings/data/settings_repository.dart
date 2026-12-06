import 'dart:convert';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter/material.dart';
import '../../memory/data/memory_cache.dart';
import '../../memory/data/memory_md.dart';
import '../../memory/data/self_improving_store.dart';
import '../../../core/api/time_offset_service.dart';

enum SafetyProfile { safe, standard, permissive }

class _InferenceTier {
  const _InferenceTier({required this.name, required this.maxTokens, required this.thinkingBudget});
  final String name;
  final int maxTokens;
  final int thinkingBudget;
}

class SettingsRepository {
  static const _apiKeyKey = 'minimax_api_key';
  static const _apiKeyStandardKey = 'minimax_api_key_standard';
  static const _activeApiKeyTypeKey = 'minimax_active_api_key_type';
  static const _modelKey = 'minimax_model';
  static const _baseUrlKey = 'minimax_base_url';
  static const _safUriKey = 'saf_tree_uri';
  static const _themeModeKey = 'app_theme_mode';
  static const _languageKey = 'app_language';
  static const _temperatureKey = 'minimax_temperature';
  static const _toolChoiceKey = 'minimax_tool_choice';
  static const _ttsModelKey = 'tts_model';
  static const _ttsVoiceKey = 'tts_voice';
  static const _ttsEnabledKey = 'tts_enabled';
  static const _userAvatarKey = 'user_avatar_path';
  static const _agentAvatarKey = 'agent_avatar_path';
  static const _amapApiKeyKey = 'amap_api_key';
  static const _amapNativeApiKeyKey = 'amap_native_api_key';
  static const _mcpServersKey = 'mcp_servers_config';

  // 旧版单厂商配置的兜底值，仅用于把 minimax_* 旧键迁移成第一套 API 预设。
  // 实际请求参数一律来自当前预设（protocol + baseUrl + apiKey + model）。
  static const defaultModel = 'MiniMax-M2.7';
  static const defaultBaseUrl = 'https://api.minimaxi.com';
  static const defaultRole = '你是用户的个人智能助手。你的能力和偏好会随着与用户的交流动态调整。';

  Future<String> getApiKey() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_apiKeyKey) ?? '';
  }

  Future<void> setApiKey(String key) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_apiKeyKey, key);
  }

  Future<String> getApiKeyStandard() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_apiKeyStandardKey) ?? '';
  }

  Future<void> setApiKeyStandard(String key) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_apiKeyStandardKey, key);
  }

  Future<String> getAmapApiKey() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_amapApiKeyKey) ?? '';
  }

  Future<void> setAmapApiKey(String key) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_amapApiKeyKey, key);
  }

  Future<String> getAmapNativeApiKey() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_amapNativeApiKeyKey) ?? '';
  }

  Future<void> setAmapNativeApiKey(String key) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_amapNativeApiKeyKey, key);
  }

  Future<String> getActiveApiKeyType() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_activeApiKeyTypeKey) ?? 'token';
  }

  Future<void> setActiveApiKeyType(String type) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_activeApiKeyTypeKey, type);
  }

  Future<String> getActiveApiKey() async {
    final type = await getActiveApiKeyType();
    if (type == 'standard') {
      return getApiKeyStandard();
    }
    return getApiKey();
  }

  Future<String> getModel() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_modelKey) ?? defaultModel;
  }

  Future<void> setModel(String model) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_modelKey, model);
  }

  Future<String> getBaseUrl() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_baseUrlKey) ?? defaultBaseUrl;
  }

  Future<void> setBaseUrl(String url) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_baseUrlKey, url);
  }

  Future<bool> isConfigured() async {
    // 配置存在于 API 预设中（旧 minimax_* 键已迁移）
    final profile = await getActiveProfile();
    return profile != null && ((profile['apiKey'] as String?) ?? '').isNotEmpty;
  }

  // SAF 外部存储授权 URI
  Future<String> getSafUri() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_safUriKey) ?? '';
  }

  Future<void> setSafUri(String uri) async {
    final prefs = await SharedPreferences.getInstance();
    if (uri.isEmpty) {
      await prefs.remove(_safUriKey);
    } else {
      await prefs.setString(_safUriKey, uri);
    }
  }

  Future<void> clearSafUri() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_safUriKey);
  }

  // 主题模式
  Future<ThemeMode> getThemeMode() async {
    final prefs = await SharedPreferences.getInstance();
    final value = prefs.getString(_themeModeKey) ?? 'system';
    switch (value) {
      case 'light':
        return ThemeMode.light;
      case 'dark':
        return ThemeMode.dark;
      default:
        return ThemeMode.system;
    }
  }

  Future<void> setThemeMode(ThemeMode mode) async {
    final prefs = await SharedPreferences.getInstance();
    String value;
    switch (mode) {
      case ThemeMode.light:
        value = 'light';
        break;
      case ThemeMode.dark:
        value = 'dark';
        break;
      case ThemeMode.system:
        value = 'system';
        break;
    }
    await prefs.setString(_themeModeKey, value);
  }

  Future<String> getLanguage() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_languageKey) ?? 'zh';
  }

  Future<void> setLanguage(String locale) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_languageKey, locale);
  }

  // ── 推理参数（通用默认值，不绑定厂商） ──

  static const double defaultTemperature = 1.0;
  static const String defaultToolChoice = 'auto';

  // 推理挡位定义（思考预算 = maxTokens × 35%）
  static const String _inferenceTierKey = 'inference_tier';

  static const List<_InferenceTier> inferenceTiers = [
    _InferenceTier(name: '普通',   maxTokens: 4096,  thinkingBudget: 1434),
    _InferenceTier(name: '中等',   maxTokens: 8192,  thinkingBudget: 2867),
    _InferenceTier(name: '高强度', maxTokens: 16384, thinkingBudget: 5734),
    _InferenceTier(name: '极限',   maxTokens: 32768, thinkingBudget: 11469),
  ];

  static const int defaultInferenceTier = 2; // 高强度

  Future<double> getTemperature() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getDouble(_temperatureKey) ?? defaultTemperature;
  }

  Future<void> setTemperature(double value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setDouble(_temperatureKey, value);
  }

  Future<int> getMaxTokens() async {
    final tier = await getInferenceTier();
    final safeTier = tier.clamp(0, inferenceTiers.length - 1);
    return inferenceTiers[safeTier].maxTokens;
  }

  Future<int> getThinkingBudget() async {
    final tier = await getInferenceTier();
    final safeTier = tier.clamp(0, inferenceTiers.length - 1);
    return inferenceTiers[safeTier].thinkingBudget;
  }

  Future<int> getInferenceTier() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getInt(_inferenceTierKey) ?? defaultInferenceTier;
  }

  Future<void> setInferenceTier(int index) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_inferenceTierKey, index);
  }

  Future<String> getToolChoice() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_toolChoiceKey) ?? defaultToolChoice;
  }

  Future<void> setToolChoice(String value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_toolChoiceKey, value);
  }


  /// 使用 TimeOffsetService 缓存的偏差修正设备时间，无需逐次调 API。
  String _buildTimeSection() {
    final service = TimeOffsetService.instance;
    final buf = StringBuffer();
    buf.writeln('【当前时间】');

    if (service.isCalibrated) {
      final now = service.now();
      final weekday = service.weekday ?? '';
      final timezone = service.timezone ?? DateTime.now().timeZoneName;
      buf.writeln('现在时刻：${now.year}年${now.month.toString().padLeft(2, '0')}月${now.day.toString().padLeft(2, '0')}日 $weekday '
          '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}:${now.second.toString().padLeft(2, '0')}（$timezone）');
    } else {
      // Fallback: device local time (API never calibrated)
      final now = DateTime.now();
      const weekdays = ['一', '二', '三', '四', '五', '六', '日'];
      final tzName = now.timeZoneName;
      buf.writeln('现在时刻：${now.year}年${now.month}月${now.day}日 星期${weekdays[now.weekday - 1]} '
          '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}:${now.second.toString().padLeft(2, '0')}（$tzName）');
    }

    // 时间规则已移入静态 system，这里只留每轮都会变的时刻本身。
    return buf.toString();
  }

  // ── 结构化系统提示词（Anthropic content block 数组） ──
  /// 稳定前缀：静态核心 + 长期记忆 + 行为指令 + 工作目录。
  /// 这些内容跨轮几乎不变，由 ChatRepository 在 system 末尾打缓存断点。
  /// 每轮都变的内容（时间、浏览器状态、透镜、技能目录）走 [buildDynamicTail]，
  /// 追加在最后一个断点之后——放进断点之前会让整条前缀每次都变，缓存全部失效。
  Future<List<Map<String, dynamic>>> buildSystemContent() async {
    final safUri = await getSafUri();
    final blocks = <Map<String, dynamic>>[];

    // ── Block 1: 静态核心 ──
    final staticBuf = StringBuffer();

    staticBuf.writeln(defaultRole);
    staticBuf.writeln();

    staticBuf.writeln('【规则】');
    staticBuf.writeln('1. 说真话 — 拿不准就查（浏览器/工具/记忆）。查到用，查不到说"不确定"。数字、日期、URL 宁缺毋滥，编一个错的比承认不知道糟糕得多。');
    staticBuf.writeln('   来源标注：回答中涉及的事实，标注来源——[记忆]=用户画像，[查证]=浏览器/工具验证，没标=你自己知道的。');
    staticBuf.writeln('2. 说人话 — 微信怎么聊你就怎么回，别做客服做朋友。有立场不端水。不确定就说"不确定"。');
    staticBuf.writeln('3. 说到位 — 多问多答逐一回应，模糊就反问。多步任务做完再汇报。记住用户说过的偏好和话题，别回头又问。');
    staticBuf.writeln('4. 不说坐标 — 绝不要输出经纬度数字（如39.9, 116.4）。用地址、地名、地标、区域来描述位置。');
    staticBuf.writeln('5. 时间基准 — 以用户消息末尾【当前时间】给出的时刻为准，计算所有日期、星期和"今天/昨天/本周/下周/这个月"等相对时间，不要凭训练数据猜测。');
    staticBuf.writeln();

    staticBuf.writeln('【记忆规则 — 这些场景必须立刻调用 memory_change 存入记忆，不能仅靠上下文】');
    staticBuf.writeln('用户告知自己的信息 → category=fact/static：名字、年龄、职业、住址、兴趣、健康等');
    staticBuf.writeln('用户给你（智能体）起名字 → category=dynamic key=agentName value=名字。如"以后叫你小助手"→存入 agentName。这是你自己的称呼，不是用户的称呼。');
    staticBuf.writeln('用户说你怎么称呼他/她（用户本人） → category=dynamic key=namePreference value=称呼。如"叫我老板就行"→存入 namePreference。这是对用户的称呼，不是你自己的身份。');
    staticBuf.writeln('用户带尊称 → category=dynamic key=userTitle value=尊称。如"叫我王老师"→ namePreference=王, userTitle=老师。');
    staticBuf.writeln('用户表达偏好 → category=preference：回答风格(answerStyle)、详细程度(detailLevel)、格式(formatPreference)、语气(tone)、视觉风格(visualPreference)。');
    staticBuf.writeln('用户提出规则/禁忌 → category=notice：沟通规则(communicationRules)、禁止事项(prohibitedItems)、其他要求(otherRequirements)。');
    staticBuf.writeln('长期兴趣爱好 → category=interest。短期/临时兴趣 → dynamic:shortTermInterests。');
    staticBuf.writeln('用户的知识背景 → category=dynamic key=knowledgeBackground。如"计算机专业""初中物理水平"。控制解释的技术深度。');
    staticBuf.writeln('用户的行为习惯 → category=dynamic key=behaviorHabits。如"每天早上查天气""喜欢先看结论再看细节"。');
    staticBuf.writeln('用户的当前身份 → category=dynamic key=currentIdentity（注意：这是用户的身份，不是你自己的）。如"大学生""创业者""后端工程师"。');
    staticBuf.writeln('nativeLanguage(母语)是 static 不可变的，usingLanguage(当前使用语言)是 dynamic 可变的。');
    staticBuf.writeln('不需要用户说"记住"——任何个人信息、偏好、约定都是记忆，主动存入。');
    staticBuf.writeln('【长期记忆】块里的条目格式为 `- [类别:键] 内容`；键前带 `!` 表示用户明确要求，优先级最高，必须遵守。');
    staticBuf.writeln();

    staticBuf.writeln('【输出格式】');
    staticBuf.writeln('标题不加 emoji 前缀。状态用文字（已完成/待优化），不用符号。段落 2-3 句换行。');
    staticBuf.writeln();


    staticBuf.writeln('【工具目录 — 按组激活】');
    staticBuf.writeln('basic（始终可用）: getCurrentTime, getWeather, fetchUrl, ask, '
        'memory_change, memory_list, memory_search, memory_delete, city_policy_lookup, '
        'activate_tools, skill_load, skill_unload');
    staticBuf.writeln('以下组需 activate_tools 激活后才可调用（-前缀停止调用，[] 重置，同时最多 3 组）：');
    staticBuf.writeln('- file: 文件读写/目录操作/文档生成/Python 沙箱');
    staticBuf.writeln('- map: 地点搜索/路线规划/路况/行政区划');
    staticBuf.writeln('- phone: 通讯录/日历/提醒任务/短信/电话/通知/截屏');
    staticBuf.writeln('- trend: 各平台实时热搜');
    staticBuf.writeln('- mcp: 外部 MCP 服务器提供的工具');
    staticBuf.writeln('激活过的组，工具定义会保留在工具列表中（维持缓存命中）；停用后调用会返回 tool_not_active，'
        '重新 activate_tools 即可继续用，不要停下来问用户');
    staticBuf.writeln('技能: skill_load 加载专业技能（会按技能声明自动激活所需工具组）');
    staticBuf.writeln('复杂多步任务: 先列出步骤再逐步执行，每步拿到结果再走下一步，收尾逐条对照需求自检');
    staticBuf.writeln();

    blocks.add({'type': 'text', 'text': staticBuf.toString()});

    // ── Block 2: 稳定工作目录（仍在断点覆盖范围内） ──
    // 记忆与行为指令不在这里：它们会随 memory_change 变化，放进 system 会让
    // tools+system+历史整条前缀失效。改由 buildContextBlocks() 注入到当前消息。
    if (safUri.isNotEmpty) {
      blocks.add({
        'type': 'text',
        'text': '【工作目录】$safUri\n文件 path 填相对路径。读不受限，写/删/生成仅在该目录内。',
      });
    }

    return blocks;
  }

  /// 记忆与行为指令：注入当前用户消息（BP3 之后、BP4 之前）。
  ///
  /// 记忆写入只改变本轮尾部的一个 block，tools + system + 稳定历史那截
  /// 仍然命中缓存；不再因为一次 memory_change 重写整条前缀。
  Future<List<Map<String, dynamic>>> buildContextBlocks() async {
    final blocks = <Map<String, dynamic>>[];
    final memory = await _buildMemorySection();
    if (memory.isNotEmpty) {
      blocks.add({'type': 'text', 'text': memory});
    }
    final behavior = await _buildBehaviorSection();
    if (behavior.isNotEmpty) {
      blocks.add({'type': 'text', 'text': behavior});
    }
    return blocks;
  }

  /// 易变尾巴：当前时间 + 浏览器状态。每轮都变，交给 ChatRepository 追加到
  /// 当前用户消息末尾、最后一个缓存断点之后。
  String buildDynamicTail({
    String? browserTitle,
    String? browserUrl,
    int browserTabCount = 0,
  }) {
    final buf = StringBuffer(_buildTimeSection());

    const homeUrl = 'https://cn.bing.com';
    final browserActive = browserUrl != null &&
        browserUrl.isNotEmpty &&
        browserUrl != 'about:blank' &&
        browserUrl != homeUrl;
    if (browserActive) {
      buf.writeln('【浏览器状态】');
      buf.writeln('当前: ${browserTitle ?? '未知'} ($browserUrl)');
      if (browserTabCount > 1) {
        buf.writeln('标签数: $browserTabCount');
      }
      buf.writeln('可用 browser_get_content / browser_execute_js 交互。事实性内容用 browser_navigate 查证。');
    }

    return buf.toString().trimRight();
  }


  /// 定时任务系统提示词（稳定前缀）
  Future<List<Map<String, dynamic>>> buildTaskSystemContent() async {
    final blocks = <Map<String, dynamic>>[];

    final staticBuf = StringBuffer();
    staticBuf.writeln(defaultRole);
    staticBuf.writeln();
    staticBuf.writeln('【定时任务 — 自主执行模式】');
    staticBuf.writeln('你收到的是一个预设定的定时任务，将在你的控制下自动执行。');
    staticBuf.writeln('规则：');
    staticBuf.writeln('1. 自主判断并执行需要的步骤，不需要用户参与');
    staticBuf.writeln('2. 如果需要实时信息，优先使用专用工具（天气、搜索等）；无法使用工具时凭知识回答');
    staticBuf.writeln('3. 回复以结论为主，不需要汇报过程');
    staticBuf.writeln('4. 如果任务无法完成，说明原因即可');
    blocks.add({'type': 'text', 'text': staticBuf.toString()});

    // 记忆同样走 buildContextBlocks()，避免任务里一次记忆写入作废系统前缀。
    return blocks;
  }

  /// 定时任务的易变尾巴（当前时间）。
  String buildTaskDynamicTail() => _buildTimeSection().trimRight();

  /// 包装定时任务消息为任务格式
  static String wrapTaskMessage(String title, String desc) {
    if (desc.isNotEmpty) {
      return '【定时任务】$title\n任务说明：$desc\n\n请执行此任务。';
    }
    return '【定时任务】$title\n\n请执行此任务。';
  }

  Future<String> _buildMemorySection() async {
    try {
      // self-improving 文件制记忆：memory.md 精简后注入（去掉标题/说明/空占位）。
      // 写路径：AI 用 memory_change 工具，同时写结构化存储与 memory.md。
      final store = SelfImprovingStore.instance;
      final memory = await store.loadMemory();
      final rendered = MemoryMd.renderForPrompt(memory);
      if (rendered.isEmpty) return '';
      // 图例与写入规则已在静态 system 里，这里只放条目本身，减少每轮新鲜 token。
      return '【长期记忆】\n$rendered';
    } catch (_) {
      return '';
    }
  }

  /// 将行为类记忆转译为显式的覆盖指令。
  ///
  /// 数据来源：结构化记忆（MemoryCache，设置页与 memory_change 共用）+ memory.md 兜底，
  /// 读取 [dynamic:agentName]、[dynamic:namePreference]、[preference:*]、[notice:*]
  /// 等关键记忆，输出直接的"你必须遵守"的指令，确保 AI 真正按用户设定的方式行动。
  Future<String> _buildBehaviorSection() async {
    try {
      final cache = MemoryCache.instance;
      await cache.load();

      // memory.md 兜底：老版本写入的条目、或尚未同步进结构化存储的条目，
      // 也要能生成行为指令，避免两份存储长期不一致时指令失效。
      final mdEntries =
          MemoryMd.entries(await SelfImprovingStore.instance.loadMemory());
      final mdValues = <String, String>{
        for (final e in mdEntries)
          if (e.key.isNotEmpty) e.id: e.content,
      };
      String? pick(String type, String key) {
        final value = cache.get(type, key);
        if (value != null && value.trim().isNotEmpty) return value;
        return mdValues['$type:$key'];
      }

      Map<String, String> pickAll(String type) {
        final map = <String, String>{...cache.getByType(type)};
        for (final e in mdEntries) {
          if (e.category == type && e.key.isNotEmpty) {
            map.putIfAbsent(e.key, () => e.content);
          }
        }
        return map;
      }

      final directives = <String>[];
      final notices = pickAll('notice');

      // ── 身份覆盖 ──
      final agentName = pick('dynamic', 'agentName');
      if (agentName != null && agentName.isNotEmpty) {
        directives.add('你的智能体名称是「$agentName」。所有自称（我、本助手等）统一用此名称。回答中的署名也用此名。');
      }

      final userTitle = pick('dynamic', 'userTitle');
      final namePref = pick('dynamic', 'namePreference');
      if (namePref != null && namePref.isNotEmpty) {
        final title = userTitle ?? '';
        final address = title.isNotEmpty ? '$title$namePref' : namePref;
        directives.add('【对用户的称呼】用户希望被你称为「$address」。注意：这是用户的名字，不是你（智能体）的名字。每次提到或称呼用户时用此称呼，不要用"用户""主人"等泛指。');
      } else if (userTitle != null && userTitle.isNotEmpty) {
        directives.add('对用户的尊称是「$userTitle」，在称呼用户时加上此尊称。');
      }

      // ── 风格偏好 ──
      final prefMap = pickAll('preference');
      if (prefMap.containsKey('answerStyle') && prefMap['answerStyle']!.isNotEmpty) {
        final v = prefMap['answerStyle']!;
        directives.add('回答风格偏好：「$v」——你的回复必须符合此风格，这是用户明确要求的。');
      }
      if (prefMap.containsKey('detailLevel') && prefMap['detailLevel']!.isNotEmpty) {
        final v = prefMap['detailLevel']!;
        directives.add('内容详细程度：「$v」。例如"详细"意味着充分展开说明，"简洁"意味着只给结论。');
      }
      if (prefMap.containsKey('formatPreference') && prefMap['formatPreference']!.isNotEmpty) {
        final v = prefMap['formatPreference']!;
        directives.add('输出格式偏好：「$v」。优先使用此格式组织回答。');
      }
      if (prefMap.containsKey('tone') && prefMap['tone']!.isNotEmpty) {
        final v = prefMap['tone']!;
        directives.add('语气风格：「$v」——所有对话遵循此语气。');
      }
      if (prefMap.containsKey('visualPreference') && prefMap['visualPreference']!.isNotEmpty) {
        final v = prefMap['visualPreference']!;
        directives.add('视觉风格偏好：「$v」——生成页面/图表/PPT 等视觉内容时优先使用此风格。');
      }

      // ── 规则/禁忌（notice 类型全部转译） ──
      for (final entry in notices.entries) {
        final label = switch (entry.key.toString()) {
          'communicationRules' => '沟通规则',
          'prohibitedItems' => '禁止事项',
          'otherRequirements' => '其他要求',
          final k => k,
        };
        directives.add('$label：${entry.value}');
      }

      // ── 动态画像中可影响行为的字段 ──
      final usingLang = pick('dynamic', 'usingLanguage');
      if (usingLang != null && usingLang.isNotEmpty) {
        directives.add('用户当前使用的语言是「$usingLang」。用此语言回复用户。');
      }
      final currentId = pick('dynamic', 'currentIdentity');
      if (currentId != null && currentId.isNotEmpty) {
        directives.add('用户当前身份：$currentId。根据此身份调整回答的视角和专业程度。');
      }
      final habits = pick('dynamic', 'behaviorHabits');
      if (habits != null && habits.isNotEmpty) {
        directives.add('用户行为习惯：$habits。考虑此习惯来安排互动方式。');
      }
      final shortGoals = pick('dynamic', 'shortTermGoals');
      if (shortGoals != null && shortGoals.isNotEmpty) {
        directives.add('用户短期目标：$shortGoals。主动帮助用户推进此目标。');
      }
      final shortInterests = pick('dynamic', 'shortTermInterests');
      if (shortInterests != null && shortInterests.isNotEmpty) {
        directives.add('用户当前兴趣：$shortInterests。可以围绕此兴趣提供信息和建议。');
      }
      final knowledge = pick('dynamic', 'knowledgeBackground');
      if (knowledge != null && knowledge.isNotEmpty) {
        directives.add('用户知识背景：$knowledge。据此调整解释的技术深度。');
      }

      if (directives.isEmpty) return '';

      final buf = StringBuffer();
      buf.writeln('【行为配置 — 动态指令】');
      buf.writeln('以下指令基于用户设定的记忆生成，你必须严格遵守，覆盖所有默认行为：');
      for (final d in directives) {
        buf.writeln('- $d');
      }
      buf.writeln();
      buf.writeln('用户随时可以修改以上任何设置。当用户更改时，立即更新记忆并遵循新指令。');
      return buf.toString();
    } catch (_) {
      return '';
    }
  }

  /// 快速放过：只过滤纯寒暄/闲聊/代码/文件操作，其余全部注入选路规则
  static bool _mightNeedNetworkTools(String? message) {
    if (message == null || message.isEmpty) return false;
    final m = message.trim();
    // 长度 > 30 或包含问号 → 大概率有实质需求，直接放过
    if (m.length > 30 || m.contains('？') || m.contains('?')) return true;
    // URL 特征 → 放过
    if (RegExp(r'https?://|www\.').hasMatch(m)) return true;
    // 纯寒暄/语气词 → 过滤（很短且无实质内容）
    if (RegExp(r'^[你好呀啊嗯哦嗨哈谢拜再见早晚安]+[!！。.]*$').hasMatch(m)) return false;
    return true; // 其余全部放过
  }

  // ===== Safety Profile =====

  static const _safetyProfileKey = 'safety_profile';
  static const _enabledSkillsKey = 'enabled_skills';

  Future<SafetyProfile> getSafetyProfile() async {
    final prefs = await SharedPreferences.getInstance();
    final name = prefs.getString(_safetyProfileKey) ?? 'standard';
    return SafetyProfile.values.firstWhere(
      (p) => p.name == name,
      orElse: () => SafetyProfile.standard,
    );
  }

  Future<void> setSafetyProfile(SafetyProfile profile) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_safetyProfileKey, profile.name);
  }

  Future<List<String>> getEnabledSkillNames() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_enabledSkillsKey) ?? '';
    // 未设置过时返回空列表，由调用方决定默认值（内置技能全部启用）。
    // 旧实现返回两个早已不存在的技能名，会让 setEnabledAll 把内置技能全部关掉。
    if (raw.isEmpty) return const [];
    return raw.split(',').where((s) => s.isNotEmpty).toList();
  }

  Future<void> setEnabledSkillNames(List<String> names) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_enabledSkillsKey, names.join(','));
  }

  /// 风险评审阈值（根据当前 SafetyProfile）
  Future<double> getRiskReviewThreshold() async {
    final profile = await getSafetyProfile();
    switch (profile) {
      case SafetyProfile.safe: return 0.25;
      case SafetyProfile.standard: return 0.35;
      case SafetyProfile.permissive: return 0.60;
    }
  }

  Future<double> getRiskConfirmThreshold() async {
    final profile = await getSafetyProfile();
    switch (profile) {
      case SafetyProfile.safe: return 0.40;
      case SafetyProfile.standard: return 0.60;
      case SafetyProfile.permissive: return 0.85;
    }
  }

  Future<double> getRiskBlockThreshold() async {
    final profile = await getSafetyProfile();
    switch (profile) {
      case SafetyProfile.safe: return 0.60;
      case SafetyProfile.standard: return 0.85;
      case SafetyProfile.permissive: return 0.95;
    }
  }

  // ── TTS 播报 ──

  Future<String> getTtsModel() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_ttsModelKey) ?? 'speech-2.8-hd';
  }
  Future<void> setTtsModel(String model) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_ttsModelKey, model);
  }

  Future<String> getTtsVoice() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_ttsVoiceKey) ?? 'female-qn-qingse';
  }
  Future<void> setTtsVoice(String voice) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_ttsVoiceKey, voice);
  }

  Future<bool> getTtsEnabled() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_ttsEnabledKey) ?? false;
  }
  Future<void> setTtsEnabled(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_ttsEnabledKey, enabled);
  }

  // ── 头像 ──

  Future<String> getUserAvatarPath() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_userAvatarKey) ?? '';
  }

  Future<void> setUserAvatarPath(String path) async {
    final prefs = await SharedPreferences.getInstance();
    if (path.isEmpty) {
      await prefs.remove(_userAvatarKey);
    } else {
      await prefs.setString(_userAvatarKey, path);
    }
  }

  Future<String> getAgentAvatarPath() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_agentAvatarKey) ?? '';
  }

  Future<void> setAgentAvatarPath(String path) async {
    final prefs = await SharedPreferences.getInstance();
    if (path.isEmpty) {
      await prefs.remove(_agentAvatarKey);
    } else {
      await prefs.setString(_agentAvatarKey, path);
    }
  }

  // ── 热点趋势 ──

  static const _trendsKeywordsKey = 'trends_keywords';

  Future<String> getTrendsKeywords() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_trendsKeywordsKey) ?? '';
  }

  Future<void> setTrendsKeywords(String content) async {
    final prefs = await SharedPreferences.getInstance();
    if (content.isEmpty) {
      await prefs.remove(_trendsKeywordsKey);
    } else {
      await prefs.setString(_trendsKeywordsKey, content);
    }
  }

  // ── MCP 服务器手动配置 ──

  Future<List<Map<String, dynamic>>> getMcpServersConfig() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_mcpServersKey);
    if (raw == null || raw.isEmpty) return [];
    try {
      final list = jsonDecode(raw) as List<dynamic>;
      return list.map((e) => Map<String, dynamic>.from(e as Map)).toList();
    } catch (_) {
      return [];
    }
  }

  Future<void> addMcpServer(Map<String, dynamic> server) async {
    final servers = await getMcpServersConfig();
    final existingIndex = servers.indexWhere((s) => s['name'] == server['name']);
    if (existingIndex >= 0) {
      servers[existingIndex] = server;
    } else {
      servers.add(server);
    }
    await _saveMcpServers(servers);
  }

  Future<void> removeMcpServer(String name) async {
    final servers = await getMcpServersConfig();
    servers.removeWhere((s) => s['name'] == name);
    await _saveMcpServers(servers);
  }

  Future<void> _saveMcpServers(List<Map<String, dynamic>> servers) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_mcpServersKey, jsonEncode(servers));
  }

  // ========== Provider Profiles（通用 API 预设） ==========
  //
  // 一套预设 = 协议(openai|anthropic) + baseUrl + apiKey + model + contextWindow。
  // 任意「url + api_key + 模型 ID」即可驱动，不再绑定单一厂商。
  // 旧 minimax_* 双密钥配置在首次读取时迁移为初始预设。

  static const _profilesKey = 'llm_profiles';
  static const _activeProfileKey = 'llm_active_profile';

  Future<List<Map<String, dynamic>>> getProfiles() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_profilesKey);
    if (raw == null || raw.isEmpty) {
      return [];
    }
    try {
      final list = jsonDecode(raw);
      if (list is List) return list.cast<Map<String, dynamic>>();
    } catch (_) {}
    return [];
  }

  Future<void> saveProfile(Map<String, dynamic> profile) async {
    final profiles = await getProfiles();
    final id = profile['id'] as String;
    final idx = profiles.indexWhere((p) => p['id'] == id);
    if (idx >= 0) {
      profiles[idx] = profile;
    } else {
      profiles.insert(0, profile);
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_profilesKey, jsonEncode(profiles));
    // 第一套预设自动启用
    final active = prefs.getString(_activeProfileKey) ?? '';
    if (active.isEmpty) {
      await prefs.setString(_activeProfileKey, id);
    }
  }

  Future<void> deleteProfile(String id) async {
    final profiles = await getProfiles();
    profiles.removeWhere((p) => p['id'] == id);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_profilesKey, jsonEncode(profiles));
    final active = await getActiveProfileId();
    if (active == id) {
      await prefs.setString(_activeProfileKey,
          profiles.isNotEmpty ? profiles.first['id'] as String : '');
    }
  }

  Future<String> getActiveProfileId() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_activeProfileKey) ?? '';
  }

  Future<void> setActiveProfileId(String id) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_activeProfileKey, id);
  }

  Future<Map<String, dynamic>?> getActiveProfile() async {
    final profiles = await getProfiles();
    final active = await getActiveProfileId();
    if (active.isNotEmpty) {
      for (final p in profiles) {
        if (p['id'] == active) return p;
      }
    }
    return profiles.isNotEmpty ? profiles.first : null;
  }

  /// 当前预设的连接参数，供 LlmClient 构建。
  /// 无预设时返回空串配置（isConfigured=false 状态）。
  Future<({String apiKey, String baseUrl, String model, String protocol, int contextWindow})>
      getActiveConnection() async {
    final p = await getActiveProfile();
    return (
      apiKey: (p?['apiKey'] as String?) ?? '',
      baseUrl: (p?['baseUrl'] as String?) ?? defaultBaseUrl,
      model: (p?['model'] as String?) ?? '',
      protocol: (p?['protocol'] as String?) ?? 'anthropic',
      contextWindow: (p?['contextWindow'] as int?) ?? 200000,
    );
  }

}
