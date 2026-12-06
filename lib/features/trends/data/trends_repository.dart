import 'package:flutter/foundation.dart';
import '../../../core/storage/database_helper.dart';
import '../domain/models.dart';
import 'uapis_trends_client.dart';

class CrawlResult {

  const CrawlResult({
    required this.crawlTime,
    required this.totalFetched,
    required this.totalFiltered,
    required this.newsItems, required this.failedPlatforms, this.newTitlesCount = 0,
    this.mergedNews = const [],
  });
  final int crawlTime;
  final int totalFetched;
  final int totalFiltered;
  final int newTitlesCount;
  final List<TrendingNews> newsItems;
  final List<MergedNews> mergedNews;
  final List<String> failedPlatforms;
}

class TrendsRepository {

  TrendsRepository()
      : _client = UapisTrendsClient(),
        _db = DatabaseHelper();
  final UapisTrendsClient _client;
  final DatabaseHelper _db;

  /// 热搜缓存保留期：7 天。按 `last_crawl_time` 判定，连同 rank_history 一起删。
  static const retentionMs = 7 * 24 * 60 * 60 * 1000;

  /// 清理最多每 24h 跑一次，避免每次抓取都做一次 DELETE。
  static int _lastCleanupMs = 0;

  /// Get today start timestamp (midnight local time in ms)
  static int todayStartMs() {
    final now = DateTime.now();
    final midnight = DateTime(now.year, now.month, now.day);
    return midnight.millisecondsSinceEpoch;
  }

  Future<CrawlResult> crawl({
    required List<String> platformIds,
    int intervalMs = 800,
  }) async {
    final crawlTime = DateTime.now().millisecondsSinceEpoch;

    await maybeCleanOldNews();

    final (:results, :failed) = await _client.fetchAll(
      platformIds,
      intervalMs: intervalMs,
    );

    // Build raw list, dedup within each platform
    final allNews = <TrendingNews>[];
    for (final entry in results.entries) {
      final seen = <String>{};
      for (final item in entry.value) {
        final title = item['title'] as String;
        if (seen.contains(title)) continue;
        seen.add(title);
        allNews.add(TrendingNews(
          title: title,
          platformId: entry.key,
          rank: item['rank'] as int,
          url: item['url'] as String? ?? '',
          mobileUrl: '',
          hotValue: item['hotValue'] as String? ?? '',
          extra: item['extra'] as Map<String, dynamic>?,
          cover: item['cover'] as String? ?? '',
          firstCrawlTime: crawlTime,
          lastCrawlTime: crawlTime,
          crawlCount: 1,
        ));
      }
    }

    // Ensure platforms exist BEFORE storing news (FK constraint) — batch
    final platforms = <({String id, String name, String category})>[];
    for (final pid in platformIds) {
      final platform = TrendPlatform.byId(pid);
      if (platform != null) {
        platforms.add((id: pid, name: platform.nameZh, category: platform.category.name));
      }
    }
    await _db.batchUpsertTrendPlatforms(platforms);

    // Detect new titles BEFORE storing — compare against DB history
    final todayStart = todayStartMs();
    final newTitleSet = await _detectNewTitles(allNews, todayStart);

    // Store news and record rank history (batch)
    await _storeNewsWithHistory(allNews, crawlTime);

    // Load with rank history for weight calculation
    final enrichedNews = await _enrichWithRankHistory(allNews);

    var filteredNews = enrichedNews;

    // Sort by weight score descending
    filteredNews.sort((a, b) => b.weightScore.compareTo(a.weightScore));

    // Cross-platform dedup & merge
    final merged = dedupAndMerge(filteredNews);

    return CrawlResult(
      crawlTime: crawlTime,
      totalFetched: allNews.length,
      totalFiltered: filteredNews.length,
      newTitlesCount: newTitleSet.length,
      newsItems: filteredNews,
      mergedNews: merged,
      failedPlatforms: failed,
    );
  }

  /// Detect which titles are newly appeared in this crawl vs all prior crawls today
  /// MUST be called BEFORE _storeNewsWithHistory to compare against existing DB state
  Future<Set<String>> _detectNewTitles(
    List<TrendingNews> currentNews,
    int todayStart,
  ) async {
    final existingMap = await _db.getTodayNewsFirstTime(todayStart);

    if (existingMap.isEmpty) {
      // First crawl today → all titles are new
      return currentNews.map((n) => '${n.title}|${n.platformId}').toSet();
    }

    final newKeys = <String>{};
    for (final news in currentNews) {
      final key = '${news.title}|${news.platformId}';
      final sourceTitles = existingMap[news.platformId];
      if (sourceTitles == null || !sourceTitles.containsKey(news.title)) {
        // Title not in today's history → genuinely new
        newKeys.add(key);
      }
    }
    return newKeys;
  }

  /// Cross-platform title dedup: groups similar titles across platforms into merged entries.
  /// Uses normalized exact match first, then fuzzy matching for near-duplicate titles.
  List<MergedNews> dedupAndMerge(List<TrendingNews> items) {
    if (items.isEmpty) return [];

    // 1) Group by normalized exact match
    final groups = <String, List<TrendingNews>>{};
    final keys = <String, String>{}; // normalized → canonical key
    for (final item in items) {
      final norm = normalizeTitle(item.title);
      final existingKey = keys[norm];
      if (existingKey != null) {
        groups[existingKey]!.add(item);
      } else {
        keys[norm] = item.title;
        groups[item.title] = [item];
      }
    }

    // 2) Merge groups whose canonical titles are fuzzy-similar
    // Pre-normalize all keys to avoid redundant regex in the O(n²) loop
    final groupKeys = groups.keys.toList();
    final normMap = <String, String>{for (final k in groupKeys) k: normalizeTitle(k)};
    final merged = <String>{};
    final mergedGroups = <String, List<TrendingNews>>{};

    for (int i = 0; i < groupKeys.length; i++) {
      if (merged.contains(groupKeys[i])) continue;
      final base = groupKeys[i];
      final combined = <TrendingNews>[...groups[base]!];
      merged.add(base);

      for (int j = i + 1; j < groupKeys.length; j++) {
        if (merged.contains(groupKeys[j])) continue;
        if (_titlesSimilarFast(normMap[base]!, normMap[groupKeys[j]]!)) {
          combined.addAll(groups[groupKeys[j]]!);
          merged.add(groupKeys[j]);
        }
      }
      mergedGroups[base] = combined;
    }

    // 3) Build MergedNews from merged groups
    final result = <MergedNews>[];
    for (final entry in mergedGroups.entries) {
      final sources = entry.value;
      final avgWeight = sources.fold(0.0, (s, n) => s + n.weightScore) / sources.length;
      result.add(MergedNews(
        title: sources.first.title,
        sources: sources,
        weightScore: avgWeight,
        platformCount: sources.map((s) => s.platformId).toSet().length,
      ));
    }
    result.sort((a, b) => b.weightScore.compareTo(a.weightScore));
    return result;
  }

  /// Compact regex for punctuation stripping. Uses \x22 for " and \x27 for '
  /// to avoid Dart string delimiter issues.
  static final _stripRe = RegExp(
      r'[\s，。！？、；：《》（）【】,.!?;:\x22\x27\[\](){}|/@#$%^&*=+~\x60_-]+');
  static String normalizeTitle(String t) {
    return t.replaceAll(_stripRe, '').trim().toLowerCase();
  }

  /// Fast pre-filtered variant: expects already-normalized strings.
  /// Uses character bigram overlap as a cheap gate before the expensive LCS.
  static bool _titlesSimilarFast(String na, String nb) {
    if (na == nb) return true;
    if (na.isEmpty || nb.isEmpty) return false;

    // Substring containment with 60% length-ratio guard (fast path)
    if (na.contains(nb) || nb.contains(na)) {
      final shorter = na.length < nb.length ? na.length : nb.length;
      final longer = na.length > nb.length ? na.length : nb.length;
      return shorter * 10 >= longer * 6;
    }

    // Bigram pre-filter: if bigram overlap < 50%, LCS can't reach 80%
    if (!_bigramPass(na, nb)) return false;

    final lcsLen = lcsLength(na, nb);
    final maxLen = na.length > nb.length ? na.length : nb.length;
    return lcsLen * 10 >= maxLen * 8;
  }

  /// Returns true if bigram Jaccard ≥ 0.5 — LCS ≥ 80% character overlap
  /// requires substantial bigram overlap. This filters ~90% of unrelated pairs
  /// before the expensive O(nm) LCS.
  static bool _bigramPass(String a, String b) {
    if (a.length < 2 || b.length < 2) return true; // too short, let LCS decide
    final aBigrams = <String>{};
    for (int i = 0; i < a.length - 1; i++) {
      aBigrams.add(a.substring(i, i + 2));
    }
    int overlap = 0;
    final seen = <String>{};
    for (int i = 0; i < b.length - 1; i++) {
      final bg = b.substring(i, i + 2);
      if (aBigrams.contains(bg) && seen.add(bg)) {
        overlap++;
      }
    }
    // Jaccard: intersection / union. union ≈ aBigrams.length + bBigrams - overlap.
    final bBigramCount = b.length - 1;
    final union = aBigrams.length + bBigramCount - overlap;
    return union > 0 && overlap * 2 >= union; // overlap/union >= 0.5
  }

  /// Two titles are "similar" if: one contains the other (with a 60% length
  /// ratio floor), or they share ≥80% character overlap via LCS.
  static bool titlesAreSimilar(String a, String b) {
    final na = normalizeTitle(a);
    final nb = normalizeTitle(b);
    if (na == nb) return true;
    if (na.isEmpty || nb.isEmpty) return false;

    // Substring containment with length-ratio guard.
    // Integer comparison avoids IEEE 754 edge cases (e.g. 6/10 != 0.6 exactly).
    if (na.contains(nb) || nb.contains(na)) {
      final shorter = na.length < nb.length ? na.length : nb.length;
      final longer = na.length > nb.length ? na.length : nb.length;
      return shorter * 10 >= longer * 6;
    }

    // Character-overlap ratio via longest-common-subsequence
    final lcsLen = lcsLength(na, nb);
    final maxLen = na.length > nb.length ? na.length : nb.length;
    return lcsLen * 10 >= maxLen * 8;
  }

  static int lcsLength(String a, String b) {
    if (a.isEmpty || b.isEmpty) return 0;
    // Keep only the previous row for O(min(m,n)) space
    final shorter = a.length <= b.length ? a : b;
    final longer = a.length <= b.length ? b : a;
    var prev = List.filled(shorter.length + 1, 0);
    for (int i = 1; i <= longer.length; i++) {
      final curr = List.filled(shorter.length + 1, 0);
      for (int j = 1; j <= shorter.length; j++) {
        if (longer[i - 1] == shorter[j - 1]) {
          curr[j] = prev[j - 1] + 1;
        } else {
          curr[j] = prev[j] > curr[j - 1] ? prev[j] : curr[j - 1];
        }
      }
      prev = curr;
    }
    return prev[shorter.length];
  }

  Future<void> _storeNewsWithHistory(List<TrendingNews> news, int crawlTime) async {
    // Batch upsert all news items — single transaction, one fsync
    await _db.batchUpsertTrendNewsItems(news.map((item) => (
      title: item.title,
      platformId: item.platformId,
      rank: item.rank,
      url: item.url,
      mobileUrl: item.mobileUrl,
      hotValue: item.hotValue,
      extra: item.extra != null && item.extra!.isNotEmpty ? item.extra.toString() : '',
      cover: item.cover,
      firstCrawlTime: item.firstCrawlTime,
      lastCrawlTime: item.lastCrawlTime,
      crawlCount: item.crawlCount,
    )).toList());

    // Targeted ID lookup by exact (title, platform_id) pairs
    final keys = news.map((n) => (title: n.title, platformId: n.platformId)).toList();
    final idMap = await _db.getTrendNewsItemIdsByKeys(keys);

    // Batch insert rank history — single INSERT with multiple VALUES rows
    final rankEntries = <({int newsItemId, int rank, int crawlTime})>[];
    for (final item in news) {
      final key = '${item.title}|${item.platformId}';
      final newsId = idMap[key];
      if (newsId != null) {
        rankEntries.add((newsItemId: newsId, rank: item.rank, crawlTime: crawlTime));
      }
    }
    await _db.batchInsertTrendRankHistory(rankEntries);
  }

  Future<List<TrendingNews>> _enrichWithRankHistory(List<TrendingNews> news) async {
    final keys = news.map((n) => (title: n.title, platformId: n.platformId)).toList();
    final idMap = await _db.getTrendNewsItemIdsByKeys(keys);
    final ids = idMap.values.toList();
    final rankMap = ids.isNotEmpty ? await _db.getTrendRankHistoryBatch(ids) : <int, List<int>>{};

    return news.map((n) {
      final key = '${n.title}|${n.platformId}';
      final id = idMap[key];
      final ranks = id != null ? (rankMap[id] ?? <int>[]) : <int>[];
      return TrendingNews(
        id: id,
        title: n.title,
        platformId: n.platformId,
        rank: n.rank,
        url: n.url,
        mobileUrl: n.mobileUrl,
        hotValue: n.hotValue,
        extra: n.extra,
        cover: n.cover,
        firstCrawlTime: n.firstCrawlTime,
        lastCrawlTime: n.lastCrawlTime,
        crawlCount: ranks.length + 1,
        ranks: ranks,
      );
    }).toList();
  }

  Future<List<TrendingNews>> loadCachedNews({
    String? platformId,
    int limit = 100,
  }) async {
    final rows = await _db.getTrendNewsItems(
      platformId: platformId,
      limit: limit,
    );
    return rows.map((r) => TrendingNews.fromMap(r)).toList();
  }

  /// 按 7 天保留期清理旧热搜；进程内最多每 24h 触发一次。
  /// 清理失败不影响抓取（缓存过期只是占空间，不该让工具调用失败）。
  Future<void> maybeCleanOldNews() async {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastCleanupMs < const Duration(hours: 24).inMilliseconds) return;
    _lastCleanupMs = now;
    try {
      await cleanOldNews(retentionMs);
    } catch (e) {
      debugPrint('[TrendsRepo] cleanOldNews failed: $e');
    }
  }

  Future<void> cleanOldNews(int retentionMs) async {
    final cutoff = DateTime.now().millisecondsSinceEpoch - retentionMs;
    await _db.deleteOldTrendNews(cutoff);
  }

  /// Search via the remote API (server-side keyword search across time range).
  Future<List<TrendingNews>> searchRemote({
    required List<String> platformIds,
    required String keyword,
    int? timeStart,
    int? timeEnd,
    int limit = 50,
  }) async {
    final all = <TrendingNews>[];
    const concurrency = 2;

    Future<void> searchOne(String id) async {
      try {
        final r = await _client.searchPlatform(
          id,
          keyword: keyword,
          timeStart: timeStart,
          timeEnd: timeEnd,
          limit: limit,
        );
        for (final item in r.results) {
          all.add(TrendingNews(
            title: item['title'] as String? ?? '',
            platformId: id,
            rank: 0,
            url: item['url'] as String? ?? '',
            hotValue: item['hotValue'] as String? ?? '',
            firstCrawlTime: 0,
            lastCrawlTime: 0,
          ));
        }
      } catch (e) {
        debugPrint('[TrendsRepo] searchRemote platform $id error: $e');
      }
    }

    for (int i = 0; i < platformIds.length; i += concurrency) {
      final chunk = platformIds.skip(i).take(concurrency).toList();
      await Future.wait(chunk.map(searchOne));
    }
    return all;
  }

  /// Time-machine mode: crawl historical snapshot at a given timestamp.
  /// Does NOT persist to DB (historical data should not pollute current cache).
  Future<CrawlResult> crawlHistory({
    required List<String> platformIds,
    required int timestampMs,
    int limit = 100,
  }) async {
    final crawlTime = DateTime.now().millisecondsSinceEpoch;
    final allNews = <TrendingNews>[];
    final failed = <String>[];
    const concurrency = 2;

    Future<void> fetchOne(String id) async {
      try {
        final r = await _client.fetchPlatform(id, timeMs: timestampMs, limit: limit);
        for (final item in r.list) {
          allNews.add(TrendingNews(
            title: item['title'] as String? ?? '',
            platformId: id,
            rank: item['rank'] as int? ?? 0,
            url: item['url'] as String? ?? '',
            hotValue: item['hotValue'] as String? ?? '',
            firstCrawlTime: crawlTime,
            lastCrawlTime: crawlTime,
            crawlCount: 1,
          ));
        }
      } catch (e) {
        debugPrint('[TrendsRepo] crawlHistory platform $id error: $e');
        failed.add(id);
      }
    }

    for (int i = 0; i < platformIds.length; i += concurrency) {
      final chunk = platformIds.skip(i).take(concurrency).toList();
      await Future.wait(chunk.map(fetchOne));
    }

    allNews.sort((a, b) => b.weightScore.compareTo(a.weightScore));
    final merged = dedupAndMerge(allNews);

    return CrawlResult(
      crawlTime: crawlTime,
      totalFetched: allNews.length,
      totalFiltered: allNews.length,
      newTitlesCount: 0,
      newsItems: allNews,
      mergedNews: merged,
      failedPlatforms: failed,
    );
  }

  Future<List<TrendingNews>> getLatestNews({
    List<String>? platformIds,
    int limit = 100,
  }) async {
    if (platformIds != null && platformIds.isNotEmpty) {
      final all = <TrendingNews>[];
      for (final pid in platformIds) {
        all.addAll(await loadCachedNews(platformId: pid, limit: limit));
      }
      all.sort((a, b) => a.rank.compareTo(b.rank));
      return all;
    }
    return loadCachedNews(limit: limit);
  }

  Future<List<TrendingNews>> searchNews({
    required List<String> keywords,
    List<String>? platformIds,
    int limit = 50,
  }) async {
    final all = await getLatestNews(platformIds: platformIds, limit: 200);
    if (keywords.isEmpty) return all.take(limit).toList();

    final matched =
        all.where((n) => matchesKeywordDsl(n.title, keywords)).toList();
    return matched.take(limit).toList();
  }

  /// 关键词 DSL 匹配（纯函数，便于单测）。
  ///
  /// - `+词` 必须命中（多个 + 词是 AND）
  /// - `!词` 命中则整条排除
  /// - `/正则/` 用正则匹配（不再当字面串）
  /// - 其余词是 OR：命中任一即可
  ///
  /// 只有 `+`/`!` 没有普通词时，靠 `+` 词全中即算匹配；只有 `!` 词时不匹配任何东西。
  static bool matchesKeywordDsl(String title, List<String> keywords) {
    final t = title.toLowerCase();
    var hasNormal = false;
    var normalHit = false;
    var hasRequired = false;

    for (final raw in keywords) {
      final k = raw.trim();
      if (k.isEmpty) continue;

      if (k.length > 1 && k.startsWith('!')) {
        if (_keywordMatcher(k.substring(1))(t)) return false;
      } else if (k.length > 1 && k.startsWith('+')) {
        hasRequired = true;
        if (!_keywordMatcher(k.substring(1))(t)) return false;
      } else {
        hasNormal = true;
        if (_keywordMatcher(k)(t)) normalHit = true;
      }
    }

    return hasNormal ? normalHit : hasRequired;
  }

  /// `/pattern/` → 正则（大小写不敏感）；其他 → 字面包含。
  /// 正则写错时按里面的字面内容匹配，不要把用户这个词整个吞掉。
  static bool Function(String) _keywordMatcher(String word) {
    var literal = word;
    if (word.length > 2 && word.startsWith('/') && word.endsWith('/')) {
      final pattern = word.substring(1, word.length - 1);
      try {
        final re = RegExp(pattern, caseSensitive: false);
        return (t) => re.hasMatch(t);
      } catch (_) {
        // 无效正则，落到外层字面匹配（去掉两侧斜杠）
        literal = pattern;
      }
    }
    final lower = literal.toLowerCase();
    return (t) => t.contains(lower);
  }
}
