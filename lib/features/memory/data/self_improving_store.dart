/// SelfImprovingStore — self-improving 风格的 Markdown 文件记忆存储。
///
/// 目录结构（App 数据目录下 self-improving/）：
/// ```
/// self-improving/
/// ├── memory.md          # HOT 层，≤100 行，每轮注入系统提示词
/// ├── index.md           # 主题索引
/// ├── corrections.md     # 纠正日志（追加式，最近 50 条）
/// ├── heartbeat-state.md # 心跳整理状态
/// └── projects/          # 项目级命名空间（预留）
/// ```
///
/// 读写规则（由 self-improving skill 细则约束 AI 行为）：
/// - 用户纠正/偏好 → 追加 corrections.md + 视重要性更新 memory.md
/// - memory.md 超过 100 行 → 心跳任务整理（提升/降级/归档）
/// - 全部为纯 Markdown，AI 通过 memory_* 工具或文件工具读写
library;

import 'dart:async';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

class SelfImprovingStore {
  SelfImprovingStore._();
  static final SelfImprovingStore instance = SelfImprovingStore._();

  Directory? _dir;
  Future<Directory> dir() async {
    if (_dir != null) return _dir!;
    final docs = await getApplicationDocumentsDirectory();
    final d = Directory('${docs.path}${Platform.pathSeparator}self-improving');
    if (!await d.exists()) {
      await d.create(recursive: true);
      await _writeInitialTemplates(d);
    }
    _dir = d;
    return d;
  }

  Future<File> _file(String name) async {
    final d = await dir();
    return File('${d.path}${Platform.pathSeparator}$name');
  }

  /// 确保初始化（模板文件存在）
  Future<void> ensureInitialized() async {
    await dir();
  }

  Future<void> _writeInitialTemplates(Directory d) async {
    final memory = File('${d.path}${Platform.pathSeparator}memory.md');
    if (!await memory.exists()) {
      await memory.writeAsString(_initialMemory);
    }
    final corrections = File('${d.path}${Platform.pathSeparator}corrections.md');
    if (!await corrections.exists()) {
      await corrections.writeAsString(_initialCorrections);
    }
    final index = File('${d.path}${Platform.pathSeparator}index.md');
    if (!await index.exists()) {
      await index.writeAsString(_initialIndex);
    }
    final hb = File('${d.path}${Platform.pathSeparator}heartbeat-state.md');
    if (!await hb.exists()) {
      await hb.writeAsString(_initialHeartbeat);
    }
  }

  // ── 读 ──

  /// HOT 层全文（注入系统提示词）。文件不存在返回空串。
  Future<String> loadMemory() async {
    final f = await _file('memory.md');
    if (!await f.exists()) return '';
    return f.readAsString();
  }

  /// 纠正日志全文。
  Future<String> loadCorrections() async {
    final f = await _file('corrections.md');
    if (!await f.exists()) return '';
    return f.readAsString();
  }

  /// 简单文本搜索（memory.md + corrections.md 中含关键词的行）。
  /// 返回 [来源文件, 行内容] 列表。
  Future<List<(String, String)>> search(String query) async {
    final results = <(String, String)>[];
    if (query.trim().isEmpty) return results;
    final q = query.toLowerCase();
    for (final name in ['memory.md', 'corrections.md']) {
      final f = await _file(name);
      if (!await f.exists()) continue;
      final lines = await f.readAsLines();
      for (final line in lines) {
        if (line.toLowerCase().contains(q)) {
          results.add((name, line));
        }
      }
    }
    return results;
  }

  // ── 写 ──

  /// 追加纠正日志（带时间戳）。
  Future<void> appendCorrection(String entry) async {
    final f = await _file('corrections.md');
    final ts = DateTime.now().toIso8601String().substring(0, 19);
    await f.parent.create(recursive: true);
    await f.writeAsString('- [$ts] $entry\n', mode: FileMode.append);
  }

  /// 更新 memory.md：调用方传入「替换后的全文」（AI 通过工具给出新全文），
  /// 由调用方负责保证 ≤100 行；这里只做持久化与行数告警。
  Future<void> saveMemory(String content) async {
    final f = await _file('memory.md');
    await f.writeAsString(content);
    final lines = content.split('\n').length;
    if (lines > 100) {
      debugOverwriteLimit = lines;
    }
  }

  /// 保存心跳状态。
  Future<void> saveHeartbeatState(String content) async {
    final f = await _file('heartbeat-state.md');
    await f.writeAsString(content);
  }

  /// 心跳状态读取。
  Future<String> loadHeartbeatState() async {
    final f = await _file('heartbeat-state.md');
    if (!await f.exists()) return '';
    return f.readAsString();
  }

  /// 最近一次 saveMemory 超限的行数（供工具返回告警），0 = 未超限。
  int debugOverwriteLimit = 0;

  // ── 模板 ──

  static const _initialMemory = '''# 长期记忆（HOT 层）

> ≤100 行。最常用的用户偏好/事实/模式。由心跳任务定期整理。
> 条目格式：- [类别:键] 内容；键前加 ! 表示用户明确要求。

## 偏好
（暂无）

## 事实
（暂无）

## 模式
（暂无）
''';

  static const _initialCorrections = '''# 纠正日志（追加式）

> 用户纠正/反馈按时间追加，心跳任务定期消化进 memory.md。
''';

  static const _initialIndex = '''# 主题索引

> 记忆主题 → 所在文件映射。心跳任务维护。
''';

  static const _initialHeartbeat = '''# 心跳状态

- lastRun: 未运行
- lastAction: 初始化
''';
}
