/// Memory data models and enums for the revamped memory system.
library;

import 'dart:convert';

/// mem0-style memory type classification.
enum MemoryType { semantic }

/// Memory lifecycle status (ADD-only: never overwrite, only supersede).
enum MemoryStatus { active, superseded, rejected }

class MemoryEntry {

  MemoryEntry({
    required this.id,
    required this.memoryType,
    required this.content,
    required this.contentHash,
    required this.category,
    required this.createdAt, this.key,
    List<String>? entities,
    this.confidence = 'medium',
    this.source = 'ai',
    this.sourceDetail = '',
    this.status = MemoryStatus.active,
    this.supersededBy,
    this.updatedAt,
  }) : entities = entities ?? const [];

  factory MemoryEntry.fromDb(Map<String, dynamic> row) {
    return MemoryEntry(
      id: row['id'] as String,
      memoryType: MemoryType.values.firstWhere(
        (t) => t.name == row['memory_type'],
        orElse: () => MemoryType.semantic,
      ),
      content: row['content'] as String,
      contentHash: row['content_hash'] as String? ?? '',
      category: row['category'] as String? ?? 'static',
      key: row['key'] as String?,
      entities: _parseJsonList(row['entities'] as String?),
      confidence: row['confidence'] as String? ?? 'medium',
      source: row['source'] as String? ?? 'ai',
      sourceDetail: row['source_detail'] as String? ?? '',
      status: MemoryStatus.values.firstWhere(
        (s) => s.name == (row['status'] as String? ?? 'active'),
        orElse: () => MemoryStatus.active,
      ),
      supersededBy: row['superseded_by'] as String?,
      createdAt: DateTime.fromMillisecondsSinceEpoch(row['created_at'] as int),
      updatedAt: row['updated_at'] != null
          ? DateTime.fromMillisecondsSinceEpoch(row['updated_at'] as int)
          : null,
    );
  }
  final String id;
  final MemoryType memoryType;
  final String content;
  final String contentHash;
  final String category;
  final String? key;
  final List<String> entities;
  final String confidence;
  final String source;
  final String sourceDetail;
  final MemoryStatus status;
  final String? supersededBy;
  final DateTime createdAt;
  final DateTime? updatedAt;

  Map<String, dynamic> toDb() => {
        'id': id,
        'memory_type': memoryType.name,
        'content': content,
        'content_hash': contentHash,
        'category': category,
        'key': key,
        'entities': _encodeJsonList(entities),
        'confidence': confidence,
        'source': source,
        'source_detail': sourceDetail,
        'status': status.name,
        'superseded_by': supersededBy,
        'created_at': createdAt.millisecondsSinceEpoch,
        'updated_at': updatedAt?.millisecondsSinceEpoch,
      };

  static List<String> _parseJsonList(String? raw) {
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = _jsonDecode(raw);
      if (decoded is List) return decoded.cast<String>();
      return const [];
    } catch (_) {
      return const [];
    }
  }

  static String _encodeJsonList(List<String> list) {
    if (list.isEmpty) return '[]';
    return _jsonEncode(list);
  }

  static dynamic _jsonDecode(String s) {
    // Use dart:convert — imported at top
    return const _JsonCodec().decode(s);
  }

  static String _jsonEncode(List<String> list) {
    return const _JsonCodec().encode(list);
  }
}

class _JsonCodec {

  const _JsonCodec();
  final JsonDecoder _decoder = const JsonDecoder();
  final JsonEncoder _encoder = const JsonEncoder();

  dynamic decode(String s) => _decoder.convert(s);
  String encode(Object o) => _encoder.convert(o);
}
