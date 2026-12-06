import 'dart:convert';
import 'tool_registry.dart';
import '../../features/tools/domain/tool.dart';
import '../../features/trends/domain/models.dart' show TrendingNews, TrendPlatform;
import '../../features/trends/data/trends_repository.dart';
import 'tool_module.dart';
import 'tool_groups.dart';

class TrendTools implements ToolModule {
  static final TrendTools module = TrendTools._();
  TrendTools._();

  // ---- ToolModule interface ----
  @override
  String get name => 'trend';

  @override
  bool get isDynamic => false;

  @override
  Map<String, ToolGroup> get groupAssignments => {
    'trend_query': ToolGroup.trend,
  };

  static final TrendsRepository _repo = TrendsRepository();

  /// 热搜平台 ID 速查表。
  ///
  /// 原来贴在全量系统提示词里，未激活 trend 组时每轮也要付这份 token；
  /// 现在只出现在 trend_query 的 schema 描述里 —— 组没激活，模型根本看不到它。
  static String buildPlatformTable() {
    final buf = StringBuffer();
    buf.writeln('可用 platformIds（括号内为中文名）：');

    // 按类别分组
    final groups = <String, List<TrendPlatform>>{};
    for (final p in TrendPlatform.all) {
      final cat = p.category.name;
      groups.putIfAbsent(cat, () => []).add(p);
    }
    final catNames = {
      'news': '新闻资讯', 'tech': '科技/开发者', 'entertainment': '娱乐/生活',
      'community': '社区/论坛', 'game': '游戏', 'music': '音乐/阅读', 'other': '其他',
    };

    for (final entry in groups.entries) {
      final catZh = catNames[entry.key] ?? entry.key;
      final ids = entry.value.map((p) => '${p.id}(${p.nameZh})').join(', ');
      buf.writeln('  $catZh：$ids');
    }

    buf.writeln('默认平台：weibo, baidu, zhihu, douyin, toutiao, bilibili, hupu, 36kr, tieba, kuaishou');
    return buf.toString();
  }

  // In-memory cache: avoid redundant crawls within a short window.
  static String? _cachedOutput;
  static List<String>? _cachedPlatformIds;
  static int? _cachedLimit;
  static int _cacheTime = 0;
  static const _cacheTtlMs = 60000; // 60 seconds

  @override
  List<ToolDefinition> get definitions => [
    ToolDefinition(
      name: 'trend_query',
      description: '【热搜查询】一个入口覆盖实时榜、关键词搜索、话题分析和历史快照。\n'
          '\n'
          'action（必填，四选一）：\n'
          '- hot：当前各平台实时热搜榜。用户问"今天热搜""最近有什么热点""微博在讨论什么"用它。\n'
          '- search：按关键词搜热搜。普通词走远程搜索（支持 timeStart/timeEnd 限定时间范围）；'
          '带 +必含 / !排除 前缀或 /正则/ 时在本地缓存里过滤。\n'
          '- analyze：某个话题的跨平台覆盖分析（关联新闻数、覆盖平台、平台分布）。需要 title，'
          '可选 url。依赖缓存，刚启动先跑一次 hot。\n'
          '- history：过去某时刻的热搜快照（时光机）。需要 time（毫秒时间戳）。不是每个时刻都有快照。\n'
          '\n'
          '返回格式：第一行文字摘要，第二行 JSON 数组\n'
          '{"i":[{"t":"标题","p":"平台名#排名","n":覆盖平台数,"w":"权重分","u":"链接"},...]}\n'
          '\n'
          '结果为空 ≠ 出错：所有平台都超时时返回 success=false，请改用 fetchUrl 抓搜索引擎结果页；'
          'search 返回"暂无匹配"表示该词在该时间范围内确实没有热搜，可换同义词重试。\n'
          '\n'
          '${buildPlatformTable()}',
      category: ToolCategory.search,
      baseRisk: 0.02,
      tags: ['network', 'trends'],
      inputSchema: {
        'type': 'object',
        'properties': {
          'action': {
            'type': 'string',
            'description': 'hot（实时榜，默认）| search（关键词搜索）| analyze（话题分析）| history（历史快照）',
          },
          'platformIds': {
            'type': 'array',
            'items': {'type': 'string'},
            'description': '平台ID，从描述里的平台表取。不传用默认平台；传 ["all"] 查全部。',
          },
          'limit': {
            'type': 'integer',
            'description': '返回条数上限，默认 50，最大 200。',
          },
          'keywords': {
            'type': 'array',
            'items': {'type': 'string'},
            'description': 'search 用。可传单个字符串。+前缀=必须包含，!前缀=排除，/regex/=正则匹配。',
          },
          'timeStart': {
            'type': 'integer',
            'description': 'search 用。起始毫秒时间戳，仅普通关键词模式生效。',
          },
          'timeEnd': {
            'type': 'integer',
            'description': 'search 用。结束毫秒时间戳，默认当前时间。',
          },
          'title': {
            'type': 'string',
            'description': 'analyze 用。话题标题，取自 hot/search 返回的 t 字段。',
          },
          'url': {
            'type': 'string',
            'description': 'analyze 用（可选）。原文链接，取自返回的 u 字段。',
          },
          'time': {
            'type': 'integer',
            'description': 'history 用。要回溯的毫秒时间戳。无快照时调整 ±几小时重试。',
          },
        },
        'required': ['action'],
      },
    ),
  ];

  static Future<ToolResult> execute(
    String toolName,
    Map<String, dynamic> params,
  ) async {
    try {
      final action = (params['action'] as String?)?.trim().toLowerCase() ?? 'hot';
      switch (action) {
        case 'hot':
        case '':
          return _named(await _hot(params));
        case 'search':
          return _named(await _search(params));
        case 'analyze':
          return _named(await _analyze(params));
        case 'history':
          return _named(await _history(params));
        default:
          return ToolResult(
            toolName: 'trend_query',
            success: false,
            output: '',
            error: '未知 action: "$action"，可选 hot / search / analyze / history',
          );
      }
    } catch (e) {
      return ToolResult(
        toolName: 'trend_query',
        success: false,
        output: '',
        error: e.toString(),
      );
    }
  }

  /// 内部实现沿用各自的错误文案，对外统一成 trend_query 一个工具名。
  static ToolResult _named(ToolResult r) => ToolResult(
        toolName: 'trend_query',
        success: r.success,
        output: r.output,
        error: r.error,
      );

  static Future<ToolResult> _hot(Map<String, dynamic> params) async {
    final platformIdsRaw = params['platformIds'];
    final limit = params['limit'] as int? ?? 50;
    List<String>? platformIds;

    // Accept both ["all"] (array) and "all" (string) — LLMs aren't always schema-perfect
    if (platformIdsRaw is String && platformIdsRaw == 'all') {
      platformIds = TrendPlatform.allCrawlIds;
    } else if (platformIdsRaw is List && platformIdsRaw.isNotEmpty) {
      platformIds = platformIdsRaw.cast<String>();
      if (platformIds!.length == 1 && platformIds!.first == 'all') {
        platformIds = TrendPlatform.allCrawlIds;
      }
    }

    final finalIds = platformIds ?? TrendPlatform.defaultCrawlIds;

    // 60-second in-memory cache to avoid duplicate crawls
    final now = DateTime.now().millisecondsSinceEpoch;
    final cacheHit = _cachedOutput != null &&
        _cacheTime > 0 &&
        (now - _cacheTime) < _cacheTtlMs &&
        _cachedLimit == limit &&
        _listEquals(_cachedPlatformIds, finalIds);
    if (cacheHit) {
      return ToolResult(
        toolName: 'trend_query',
        success: true,
        output: _cachedOutput!,
      );
    }

    final result = await _repo.crawl(platformIds: finalIds);

    // Build compact structured output — Agent-friendly, minimal noise
    final items = <Map<String, dynamic>>[];
    String summary = '';
    if (result.mergedNews.isNotEmpty) {
      final top = result.mergedNews.take(limit).toList();
      for (final m in top) {
        final badges = m.platformNames.map((p) {
          final src = m.sources.cast<TrendingNews?>().firstWhere((s) => s!.platformName == p, orElse: () => null);
          return src != null ? '$p#${src.rank}' : p;
        }).join(' ');
        items.add({
          't': m.title,
          'p': badges,
          'n': m.platformCount,
          'w': m.weightScore.toStringAsFixed(1),
          'u': m.topUrl,
        });
      }
      final topItem = top.isNotEmpty ? top.first : null;
      final hotCount = top.where((m) => m.platformCount >= 3).length;
      final successPlatforms = result.newsItems.map((n) => n.platformId).toSet();
      final totalAttempted = successPlatforms.length + result.failedPlatforms.length;
      final statusStr = result.failedPlatforms.isNotEmpty
          ? ' | 爬取：$successPlatforms.length/$totalAttempted 平台成功，失败[${result.failedPlatforms.join('、')}]'
          : '';
      summary = '共${top.length}条，$hotCount条🔥全网热议。'
          '${topItem != null ? "最热「${topItem.title.length > 30 ? "${topItem.title.substring(0, 30)}..." : topItem.title}」权重${topItem.weightScore.toStringAsFixed(1)}" : ""}'
          '$statusStr';
    } else if (result.totalFetched == 0 && result.failedPlatforms.isNotEmpty) {
      final failedStr = result.failedPlatforms.take(5).join(', ');
      final totalAttempted = result.failedPlatforms.length;
      final msg = totalAttempted == finalIds.length
          ? '所有热搜平台当前均无法访问（网络超时）。请改用 fetchUrl 抓取搜索引擎结果页获取实时热搜。'
          : '热搜爬取失败：$totalAttempted 个平台超时'
              '（$failedStr${result.failedPlatforms.length > 5 ? '等' : ''}）。'
              '请尝试用 fetchUrl 抓取搜索引擎结果页。';
      return ToolResult(
        toolName: 'trend_query',
        success: false,
        output: msg,
        error: msg,
      );
    } else {
      final top = result.newsItems.take(limit).toList();
      for (final n in top) {
        items.add({
          't': n.title,
          'p': '${n.platformName}#${n.rank}',
          'n': 1,
          'w': n.weightScore.toStringAsFixed(1),
          'u': n.displayUrl,
        });
      }
      final successPlatforms2 = result.newsItems.map((n) => n.platformId).toSet();
      final statusStr2 = result.failedPlatforms.isNotEmpty
          ? ' | 爬取：${successPlatforms2.length}/${successPlatforms2.length + result.failedPlatforms.length} 平台成功，失败[${result.failedPlatforms.join('、')}]'
          : '';
      summary = '共${top.length}条，来自${successPlatforms2.length}个平台$statusStr2';
    }

    final output = '$summary\n${jsonEncode({'i': items})}';
    _cachedOutput = output;
    _cachedPlatformIds = finalIds;
    _cachedLimit = limit;
    _cacheTime = now;

    return ToolResult(
      toolName: 'trend_query',
      success: true,
      output: output,
    );
  }

  static bool _listEquals(List<String>? a, List<String>? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null) return a == b;
    if (a.length != b.length) return false;
    for (int i = 0; i < a.length; i++) {
      if (a[i] != b[i]) return false;
    }
    return true;
  }

  static bool _isDslKeyword(String kw) {
    return kw.startsWith('!') || kw.startsWith('+') || (kw.startsWith('/') && kw.endsWith('/'));
  }

  static Future<ToolResult> _search(Map<String, dynamic> params) async {
    final keywordsRaw = params['keywords'];
    List<String> keywords;
    if (keywordsRaw is String) {
      keywords = [keywordsRaw];
    } else if (keywordsRaw is List && keywordsRaw.isNotEmpty) {
      keywords = keywordsRaw.cast<String>();
    } else {
      return const ToolResult(
        toolName: 'trend_query',
        success: false,
        output: '',
        error: 'search 需要 keywords 参数',
      );
    }

    final platformIdsRaw = params['platformIds'];
    List<String>? platformIds;
    if (platformIdsRaw is String) {
      platformIds = [platformIdsRaw];
    } else if (platformIdsRaw is List && platformIdsRaw.isNotEmpty) {
      platformIds = platformIdsRaw.cast<String>();
    }

    // Detect mode: any DSL keyword → client-side; all plain → remote search
    final hasDsl = keywords.any(_isDslKeyword);
    if (!hasDsl) {
      // Remote API search mode
      return await _searchRemote(keywords, platformIds, params);
    }

    // Client-side DSL search (existing logic)
    // Try cache first
    var news = await _repo.searchNews(
      keywords: keywords,
      platformIds: platformIds,
      limit: 30,
    );

    // Empty cache → fresh crawl + re-search
    if (news.isEmpty) {
      final finalIds = platformIds ?? TrendPlatform.defaultCrawlIds;
      final crawlResult = await _repo.crawl(platformIds: finalIds);
      if (crawlResult.totalFetched == 0 && crawlResult.failedPlatforms.isNotEmpty) {
        return const ToolResult(
          toolName: 'trend_query',
          success: false,
          output: '热搜数据源当前不可用（所有平台网络超时）。请改用 fetchUrl 抓取搜索引擎结果页。',
          error: '热搜数据源不可用',
        );
      }
      news = await _repo.searchNews(
        keywords: keywords,
        platformIds: platformIds,
        limit: 30,
      );
    }

    // Compact format
    final items = news.map((n) => {
      't': n.title,
      'p': '${n.platformName}#${n.rank}',
      'n': 1,
      'w': n.weightScore.toStringAsFixed(1),
      'u': n.displayUrl,
    }).toList();

    final kwStr = keywords.join('、');
    final summary = news.isEmpty
        ? '关键词"$kwStr"暂无匹配热搜'
        : '"$kwStr"匹配${news.length}条';

    return ToolResult(
      toolName: 'trend_query',
      success: true,
      output: '$summary\n${jsonEncode({'i': items})}',
    );
  }

  static Future<ToolResult> _searchRemote(
    List<String> keywords,
    List<String>? platformIds,
    Map<String, dynamic> params,
  ) async {
    final keyword = keywords.join(' ');
    final timeStart = params['timeStart'] as int?;
    final timeEnd = params['timeEnd'] as int?;
    final searchIds = platformIds ?? TrendPlatform.defaultCrawlIds;

    final news = await _repo.searchRemote(
      platformIds: searchIds,
      keyword: keyword,
      timeStart: timeStart,
      timeEnd: timeEnd,
      limit: 30,
    );

    if (news.isEmpty) {
      return ToolResult(
        toolName: 'trend_query',
        success: true,
        output: '关键词"$keyword"暂无匹配热搜。',
      );
    }

    news.sort((a, b) => b.weightScore.compareTo(a.weightScore));
    final items = news.map((n) => {
      't': n.title,
      'p': n.platformName,
      'w': n.hotValue,
      'u': n.url,
    }).toList();

    return ToolResult(
      toolName: 'trend_query',
      success: true,
      output: '"$keyword"匹配${news.length}条\n${jsonEncode({'i': items})}',
    );
  }

  static Future<ToolResult> _analyze(Map<String, dynamic> params) async {
    final title = params['title'] as String? ?? '';
    final url = params['url'] as String? ?? '';

    if (title.isEmpty) {
      return const ToolResult(
        toolName: 'trend_query',
        success: false,
        output: '',
        error: 'analyze 需要 title 参数',
      );
    }

    // Search for related news across all platforms
    final keywords = title
        .split(RegExp(r'[\s，,。、！？]'))
        .where((k) => k.length > 1)
        .toList();
    final relatedNews = await _repo.searchNews(
      keywords: keywords,
      platformIds: null,
      limit: 20,
    );

    // Gather cross-platform coverage
    final platformSet = <String>{};
    final platformDetails = <String, int>{}; // platform_name → count
    final relatedItems = <Map<String, dynamic>>[];
    for (final n in relatedNews) {
      final pn = n.platformName;
      platformSet.add(pn);
      platformDetails[pn] = (platformDetails[pn] ?? 0) + 1;
      relatedItems.add({
        't': n.title,
        'p': '$pn#${n.rank}',
        'w': n.weightScore.toStringAsFixed(1),
        'u': n.displayUrl,
      });
    }

    // Build structured context output
    final buf = StringBuffer();
    buf.writeln('话题：$title');
    if (url.isNotEmpty) buf.writeln('链接：$url');
    buf.writeln();

    if (relatedNews.isEmpty) {
      buf.writeln('该话题在缓存的热搜数据中未找到直接关联新闻。');
      buf.writeln('平台覆盖：无');
    } else {
      buf.writeln('关联新闻：${relatedNews.length}条');
      buf.writeln('覆盖平台：${platformSet.length}个 (${platformSet.join('、')})');
      buf.writeln();
      buf.writeln('平台分布：');
      for (final e in platformDetails.entries) {
        buf.writeln('  ${e.key}: ${e.value}条');
      }
      buf.writeln();
      buf.writeln('相关新闻列表：');
      buf.writeln(jsonEncode({'items': relatedItems}));
    }

    return ToolResult(
      toolName: 'trend_query',
      success: true,
      output: buf.toString(),
    );
  }

  static Future<ToolResult> _history(Map<String, dynamic> params) async {
    final platformIdsRaw = params['platformIds'];
    final timeMs = params['time'] as int?;
    final limit = params['limit'] as int? ?? 50;

    List<String> platformIds;
    if (platformIdsRaw is String) {
      platformIds = [platformIdsRaw];
    } else if (platformIdsRaw is List && platformIdsRaw.isNotEmpty) {
      platformIds = platformIdsRaw.cast<String>();
    } else {
      // 未传 platformIds，默认查常用平台
      platformIds = TrendPlatform.defaultCrawlIds;
    }

    if (timeMs == null) {
      return const ToolResult(
        toolName: 'trend_query',
        success: false,
        output: '',
        error: 'history 需要 time 参数（毫秒时间戳）',
      );
    }
    final result = await _repo.crawlHistory(
      platformIds: platformIds,
      timestampMs: timeMs,
      limit: limit,
    );

    if (result.totalFetched == 0 && result.failedPlatforms.isNotEmpty) {
      final failedStr = result.failedPlatforms.take(5).join(', ');
      return ToolResult(
        toolName: 'trend_query',
        success: false,
        output: '时光机查询失败：${result.failedPlatforms.length} 个平台无历史数据'
            '（$failedStr${result.failedPlatforms.length > 5 ? '等' : ''}）。'
            '该时间点可能无快照，请尝试其他时间。',
        error: '历史快照不可用',
      );
    }

    final timeStr = DateTime.fromMillisecondsSinceEpoch(timeMs).toString().substring(0, 16);
    final items = <Map<String, dynamic>>[];
    final top = result.mergedNews.take(limit).toList();
    for (final m in top) {
      final badges = m.platformNames.map((p) {
        final src = m.sources.cast<TrendingNews?>().firstWhere((s) => s!.platformName == p, orElse: () => null);
        return src != null ? '$p#${src.rank}' : p;
      }).join(' ');
      items.add({
        't': m.title,
        'p': badges,
        'n': m.platformCount,
        'w': m.weightScore.toStringAsFixed(1),
        'u': m.topUrl,
      });
    }

    final successPlatforms = result.newsItems.map((n) => n.platformId).toSet();
    final summary = '时光机快照 $timeStr | 共${top.length}条，'
        '来自${successPlatforms.length}个平台'
        '${result.failedPlatforms.isNotEmpty ? "，失败[${result.failedPlatforms.join('、')}]" : ""}';

    return ToolResult(
      toolName: 'trend_query',
      success: true,
      output: '$summary\n${jsonEncode({'i': items})}',
    );
  }
}
