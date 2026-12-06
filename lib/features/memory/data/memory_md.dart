/// memory.md 的行级读写工具。
///
/// 行格式：`- [类别:键] 内容`，键可以为空（`- [类别] 内容`）。
/// 键前加 `!` 表示高置信（用户明确要求），例如 `- [preference:!answerStyle] 只给结论`。
/// 同类别同键只保留一条，再次写入走覆盖。
///
/// 这个类只管文本，不碰文件与数据库，方便单测。
library;

/// memory.md 中的一条记忆。
class MemoryMdEntry {
  const MemoryMdEntry({
    required this.lineIndex,
    required this.category,
    required this.key,
    required this.high,
    required this.content,
  });

  /// 在原文中的行号（0 起）。
  final int lineIndex;
  final String category;

  /// 为空表示未命名条目，不参与 key 去重。
  final String key;

  /// 是否高置信（用户明确说过）。
  final bool high;
  final String content;

  /// 去重用的稳定标识，如 `preference:answerStyle`。
  String get id => key.isEmpty ? '' : '$category:$key';
}

enum MemoryMdAction {
  /// 新增了一行。
  added,

  /// 命中了同类别同键，已覆盖旧内容。
  updated,

  /// 内容已存在（完全相同的条目），未改动。
  duplicate,

  /// 已有高置信条目，本次低置信写入被拒绝。
  keptHigh,
}

class MemoryMdResult {
  const MemoryMdResult(this.content, this.action);

  /// 写回后的文件全文。
  final String content;
  final MemoryMdAction action;
}

class MemoryMd {
  MemoryMd._();

  /// 允许的类别。与 memory_change schema 的描述保持一致。
  static const Set<String> categories = {
    'static',
    'dynamic',
    'preference',
    'notice',
    'interest',
    'fact',
    'experience',
    'plan',
    'professional',
    'health',
    'relationship',
  };

  /// 中文别名 → 英文类别，兼容模型偶尔写中文。
  static const Map<String, String> _aliases = {
    '偏好': 'preference',
    '事实': 'fact',
    '静态': 'static',
    '动态': 'dynamic',
    '注意': 'notice',
    '规则': 'notice',
    '禁忌': 'notice',
    '兴趣': 'interest',
    '计划': 'plan',
    '经历': 'experience',
    '职业': 'professional',
    '健康': 'health',
    '关系': 'relationship',
  };

  static final RegExp _entryPattern =
      RegExp(r'^\s*-\s*\[([^:\]]+)(?::([^\]]+))?\]\s*(.*)$');

  static String normalizeCategory(String? raw) {
    final value = (raw ?? '').trim();
    if (value.isEmpty) return 'fact';
    final lower = value.toLowerCase();
    if (categories.contains(lower)) return lower;
    return _aliases[value] ?? 'fact';
  }

  /// 键只保留安全字符，避免破坏 `[类别:键]` 结构。
  static String normalizeKey(String? raw) {
    final value = (raw ?? '').trim().replaceAll(RegExp(r'[\[\]:\s]+'), '');
    if (value.isEmpty) return '';
    if (value.length > 48) return value.substring(0, 48);
    return value;
  }

  /// 解析所有带方括号的条目。
  static List<MemoryMdEntry> entries(String md) {
    final result = <MemoryMdEntry>[];
    final lines = md.split('\n');
    for (var i = 0; i < lines.length; i++) {
      final match = _entryPattern.firstMatch(lines[i]);
      if (match == null) continue;
      var key = (match.group(2) ?? '').trim();
      var high = false;
      if (key.startsWith('!')) {
        high = true;
        key = key.substring(1).trim();
      }
      result.add(MemoryMdEntry(
        lineIndex: i,
        category: normalizeCategory(match.group(1)),
        key: key,
        high: high,
        content: (match.group(3) ?? '').trim(),
      ));
    }
    return result;
  }

  static String formatLine(
    String category,
    String key,
    String content, {
    required bool high,
  }) {
    final head = key.isEmpty
        ? '[$category]'
        : '[$category:${high ? '!' : ''}$key]';
    return '- $head $content';
  }

  /// 类别 → memory.md 的段落标题。
  static String sectionFor(String category) {
    switch (category) {
      case 'preference':
      case 'notice':
      case 'interest':
        return '偏好';
      case 'experience':
      case 'plan':
        return '模式';
      default:
        return '事实';
    }
  }

  /// 写入一条记忆：同类别同键覆盖，无键则按内容去重。
  ///
  /// 已有高置信条目时，低置信写入不会覆盖它（返回 [MemoryMdAction.keptHigh]）。
  static MemoryMdResult upsert(
    String md, {
    required String category,
    required String key,
    required String content,
    required bool high,
  }) {
    final normCategory = normalizeCategory(category);
    final normKey = normalizeKey(key);
    final value = content.trim();
    final lines = md.split('\n');
    final parsed = entries(md);

    if (normKey.isNotEmpty) {
      for (final entry in parsed) {
        if (entry.category != normCategory || entry.key != normKey) continue;
        if (entry.high && !high) {
          return MemoryMdResult(md, MemoryMdAction.keptHigh);
        }
        if (entry.content == value && entry.high == high) {
          return MemoryMdResult(md, MemoryMdAction.duplicate);
        }
        lines[entry.lineIndex] =
            formatLine(normCategory, normKey, value, high: high);
        return MemoryMdResult(lines.join('\n'), MemoryMdAction.updated);
      }
    }

    for (final entry in parsed) {
      if (entry.content == value) {
        return MemoryMdResult(md, MemoryMdAction.duplicate);
      }
    }

    final section = sectionFor(normCategory);
    final newLine =
        formatLine(normCategory, normKey, value, high: high);
    final header = '## $section';
    final headerIndex = lines.indexWhere((l) => l.trim() == header);

    if (headerIndex < 0) {
      final buf = StringBuffer(md.trimRight());
      if (buf.isNotEmpty) buf.write('\n\n');
      buf.writeln(header);
      buf.writeln(newLine);
      return MemoryMdResult(buf.toString(), MemoryMdAction.added);
    }

    var sectionEnd = lines.length;
    for (var i = headerIndex + 1; i < lines.length; i++) {
      if (lines[i].trimLeft().startsWith('## ')) {
        sectionEnd = i;
        break;
      }
    }

    // 段落里已有「（暂无）」占位则直接替换。
    for (var i = headerIndex + 1; i < sectionEnd; i++) {
      if (lines[i].trim() == '（暂无）') {
        lines[i] = newLine;
        return MemoryMdResult(lines.join('\n'), MemoryMdAction.added);
      }
    }

    var insertAt = sectionEnd;
    while (insertAt > headerIndex + 1 && lines[insertAt - 1].trim().isEmpty) {
      insertAt--;
    }
    lines.insert(insertAt, newLine);
    return MemoryMdResult(lines.join('\n'), MemoryMdAction.added);
  }

  /// 删除指定行号（0 起）并清理多余空行。
  static String removeLine(String md, int lineIndex) {
    final lines = md.split('\n');
    if (lineIndex < 0 || lineIndex >= lines.length) return md;
    lines.removeAt(lineIndex);
    var result = lines.join('\n');
    while (result.contains('\n\n\n')) {
      result = result.replaceAll('\n\n\n', '\n\n');
    }
    return result;
  }

  /// 注入系统提示前做一次瘦身：去掉 H1 标题、引用说明、空占位和空段落。
  static String renderForPrompt(String md) {
    final kept = <String>[];
    for (final raw in md.split('\n')) {
      final line = raw.trimRight();
      final trimmed = line.trim();
      if (trimmed.startsWith('# ')) continue;
      if (trimmed.startsWith('>')) continue;
      if (trimmed == '（暂无）') continue;
      if (trimmed.isEmpty) {
        if (kept.isNotEmpty && kept.last.isNotEmpty) kept.add('');
        continue;
      }
      kept.add(line);
    }
    while (kept.isNotEmpty && kept.last.isEmpty) {
      kept.removeLast();
    }

    // 去掉没有任何条目的段落标题。
    final result = <String>[];
    for (var i = 0; i < kept.length; i++) {
      final line = kept[i];
      if (line.trimLeft().startsWith('## ')) {
        var next = i + 1;
        while (next < kept.length && kept[next].trim().isEmpty) {
          next++;
        }
        if (next >= kept.length ||
            kept[next].trimLeft().startsWith('## ')) {
          continue;
        }
      }
      result.add(line);
    }
    while (result.isNotEmpty && result.first.trim().isEmpty) {
      result.removeAt(0);
    }
    return result.join('\n');
  }
}
