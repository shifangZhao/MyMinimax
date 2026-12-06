/// MemoryCache — mem0-style memory layer with ADD-only strategy, hash dedup,
/// relevance-based retrieval, and backward-compatible API.
library;

import 'dart:convert';
import '../../../core/api/llm_client.dart';
import '../../../core/storage/database_helper.dart';
import 'memory_entry.dart';
import 'memory_md.dart';
import 'memory_retriever.dart';
import 'content_hasher.dart';
import 'entity_extractor.dart';
import 'self_improving_store.dart';

class MemoryCache {
  MemoryCache({DatabaseHelper? db, LlmClient? client})
      : _db = db ?? DatabaseHelper(),
        _retriever = MemoryRetriever(db ?? DatabaseHelper());
  final DatabaseHelper _db;
  late MemoryRetriever _retriever;

  // --- in-memory indexes ---
  final List<MemoryEntry> _allActive = [];
  final Map<String, MemoryEntry> _byId = {};
  final Map<String, MemoryEntry> _byCategoryKey = {}; // "category:key" → entry


  bool _loaded = false;
  Future<void>? _loadFuture;

  final List<void Function()> _listeners = [];
  void Function()? onChange;

  static final MemoryCache instance = MemoryCache();

  /// 注入依赖（通过 Riverpod 延迟注入）。
  void configure({LlmClient? client}) {
    if (client != null) {
      _retriever = MemoryRetriever(_db);
    }
  }

  bool get isLoaded => _loaded;

  /// All active memories (for dedup reference during extraction).
  List<MemoryEntry> get allActive => List.unmodifiable(_allActive);

  void addListener(void Function() cb) => _listeners.add(cb);
  void removeListener(void Function() cb) => _listeners.remove(cb);

  void _notifyChange() {
    onChange?.call();
    for (final cb in _listeners) {
      cb();
    }
  }

  // ===== Load =====

  Future<void> load() async {
    if (_loaded) return;
    if (_loadFuture != null) {
      await _loadFuture;
      return;
    }
    _loadFuture = _doLoad();
    await _loadFuture;
    _loadFuture = null;
  }

  Future<void> _doLoad() async {
    _allActive.clear();
    _byId.clear();
    _byCategoryKey.clear();
    _retriever = MemoryRetriever(_db);

    // Load active memories
    final rows = await _db.getAllMemories(status: 'active');
    for (final r in rows) {
      var entry = MemoryEntry.fromDb(r);

      // Fix placeholder hashes from migration
      if (entry.contentHash.isEmpty ||
          !entry.contentHash.contains(RegExp(r'^[0-9a-f]{32,}$'))) {
        final realHash = ContentHasher.hash(entry.content);
        await _db.updateMemory(entry.id, {'content_hash': realHash});
        entry = MemoryEntry(
          id: entry.id,
          memoryType: entry.memoryType,
          content: entry.content,
          contentHash: realHash,
          category: entry.category,
          key: entry.key,
          entities: entry.entities,
          confidence: entry.confidence,
          source: entry.source,
          sourceDetail: entry.sourceDetail,
          status: entry.status,
          supersededBy: entry.supersededBy,
          createdAt: entry.createdAt,
          updatedAt: entry.updatedAt,
        );
        // fall through to add to indexes below
      }

      _allActive.add(entry);
      _byId[entry.id] = entry;
      if (entry.key != null && entry.key!.isNotEmpty) {
        _byCategoryKey['${entry.category}:${entry.key}'] = entry;
      }

      // Run entity extraction if missing (from migration)
      if (entry.entities.isEmpty && entry.content.isNotEmpty) {
        final entities = EntityExtractor.extract(entry.content);
        if (entities.isNotEmpty) {
          await _db.updateMemory(entry.id, {
            'entities': jsonEncode(entities),
          });
        }
      }
    }


    _loaded = true;
  }

  // ===== ADD-only insert =====

  /// Add a memory. Returns existing if hash-match, or new entry.
  Future<MemoryEntry> addMemory({
    required String content,
    MemoryType memoryType = MemoryType.semantic,
    String category = 'dynamic',
    String? key,
    List<String> entities = const [],
    String confidence = 'medium',
    String source = 'ai',
    String sourceDetail = '',
    bool mirrorToFile = true,
  }) async {
    final hash = ContentHasher.hash(content);

    // Hash dedup: skip if identical content already active
    for (final m in _allActive) {
      if (m.contentHash == hash) return m;
    }

    // Supersede: same category+key, higher confidence replaces old
    String? supersedes;
    if (key != null && key.isNotEmpty) {
      final existing = _byCategoryKey['$category:$key'];
      if (existing != null && _confRank(confidence) >= _confRank(existing.confidence)) {
        await _db.updateMemory(existing.id, {
          'status': 'superseded',
          'superseded_by': null, // will set after insert
        });
        supersedes = existing.id;
      }
    }

    // Auto-extract entities if not provided
    List<String> ents = entities;
    if (ents.isEmpty) {
      ents = EntityExtractor.extract(content);
    }

    final id = _genId();
    final entry = MemoryEntry(
      id: id,
      memoryType: memoryType,
      content: content,
      contentHash: hash,
      category: category,
      key: key,
      entities: ents,
      confidence: confidence,
      source: source,
      sourceDetail: sourceDetail,
      status: MemoryStatus.active,
      supersededBy: null,
      createdAt: DateTime.now(),
    );

    await _db.insertMemory(entry.toDb());

    // Update superseded_by on old entry
    if (supersedes != null) {
      await _db.updateMemory(supersedes, {'superseded_by': id});
    }

    _allActive.add(entry);
    _byId[id] = entry;
    if (key != null && key.isNotEmpty) {
      _byCategoryKey['$category:$key'] = entry;
    }

    if (mirrorToFile) {
      await _mirrorToMemoryMd(
        content: content,
        category: category,
        key: key,
        confidence: confidence,
      );
    }

    _notifyChange();
    return entry;
  }

  /// 把结构化记忆同步到 memory.md，保证设置页编辑/删除与注入内容不分叉。
  Future<void> _mirrorToMemoryMd({
    required String content,
    required String category,
    String? key,
    required String confidence,
  }) async {
    try {
      final store = SelfImprovingStore.instance;
      final md = await store.loadMemory();
      final result = MemoryMd.upsert(
        md,
        category: category,
        key: key ?? '',
        content: content,
        high: confidence == 'high' || confidence == 'manual',
      );
      if (result.content != md) {
        await store.saveMemory(result.content);
      }
    } catch (_) {
      // 记忆文件不可写时不影响结构化存储。
    }
  }

  /// 删除 memory.md 中对应的条目行。
  Future<void> _mirrorRemoveFromMemoryMd(String category, String key) async {
    if (key.isEmpty) return;
    try {
      final store = SelfImprovingStore.instance;
      var md = await store.loadMemory();
      final hits = MemoryMd.entries(md)
          .where((e) => e.category == category && e.key == key)
          .toList();
      if (hits.isEmpty) return;
      for (final hit in hits.reversed) {
        md = MemoryMd.removeLine(md, hit.lineIndex);
      }
      await store.saveMemory(md);
    } catch (_) {
      // ignore
    }
  }

  int _confRank(String c) {
    switch (c) {
      case 'manual': return 4;
      case 'high': return 3;
      case 'medium': return 2;
      case 'low': return 1;
      default: return 0;
    }
  }

  String _genId() => 'mem_${DateTime.now().microsecondsSinceEpoch}';

  // ===== Relevance retrieval =====

  /// Retrieve top-K memories relevant to [query].
  Future<List<MemoryEntry>> retrieveRelevant(String query, {int topK = 10}) async {
    if (!_loaded) await load();
    return _retriever.retrieve(
      query: query,
      activeMemories: _allActive,
      topK: topK,
    );
  }

  // ===== O(1) lookup (backward compat) =====

  String? get(String type, String key) {
    return _byCategoryKey['$type:$key']?.content;
  }

  /// 取完整条目（含置信度），用于写入前的覆盖判定。
  MemoryEntry? lookup(String type, String key) {
    return _byCategoryKey['$type:$key'];
  }

  Map<String, String> getByType(String type) {
    final result = <String, String>{};
    for (final m in _allActive) {
      if (m.category == type && m.key != null) {
        result[m.key!] = m.content;
      }
    }
    return result;
  }

  // ===== Write (backward compat) =====

  Future<void> set(String type, String key, String value, {
    String confidence = 'manual',
    String source = 'manual',
    bool confirmed = true,
  }) async {
    await addMemory(
      content: value,
      memoryType: MemoryType.semantic,
      category: type,
      key: key,
      confidence: confidence,
      source: source,
    );
  }

  Future<void> remove(String type, String key) async {
    final entry = _byCategoryKey.remove('$type:$key');
    if (entry != null) {
      await _db.deleteMemory(entry.id);
      _allActive.remove(entry);
      _byId.remove(entry.id);
      await _mirrorRemoveFromMemoryMd(type, key);
    }
    _notifyChange();
  }

}
