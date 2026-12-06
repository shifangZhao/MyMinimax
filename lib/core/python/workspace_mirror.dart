/// SAF 工作区 ↔ Python 沙箱镜像。
///
/// Python 侧只能看到普通目录，拿不到 SAF 授权；这里负责：
/// - 执行前把工作区增量拷贝到沙箱（manifest 比对 mtime/size）
/// - 执行后把新增/修改的文件增量回写工作区（删除默认不回写）
/// - 用 mtime 检测工作区在本次执行期间被外部修改，冲突文件改名保存
///
/// 限制都是为了让一次镜像足够快，避免把几百 MB 的目录塞进 MethodChannel：
/// 跳过 .git/__pycache__/node_modules 等目录、单文件 >20MB、单目录 >500 条、
/// 总文件数 >2000、总字节数 >80MB。
library;

import 'dart:convert';
import 'dart:io';

import '../saf/saf_client.dart';

class MirrorStats {
  int downloaded = 0;
  int skipped = 0;
  int uploaded = 0;
  int conflicts = 0;
  int failed = 0;
  int bytesIn = 0;
  int bytesOut = 0;
  bool truncated = false;
  final List<String> notes = <String>[];
  final List<String> uploadedPaths = <String>[];

  /// 与 [uploadedPaths] 一一对应的沙箱内相对路径，用于本地预览。
  final List<String> uploadedSources = <String>[];

  bool get isEmpty =>
      downloaded == 0 &&
      uploaded == 0 &&
      conflicts == 0 &&
      failed == 0 &&
      notes.isEmpty;

  /// 供工具结果展示的一行摘要。
  String describe() {
    final parts = <String>[];
    if (downloaded > 0) parts.add('同步入 $downloaded 个文件');
    if (uploaded > 0) parts.add('回写 $uploaded 个文件');
    if (conflicts > 0) parts.add('$conflicts 个冲突已另存');
    if (failed > 0) parts.add('$failed 个失败');
    if (truncated) parts.add('已达镜像上限，部分文件未处理');
    return parts.isEmpty ? '' : parts.join('，');
  }
}

class _ManifestEntry {
  const _ManifestEntry({required this.size, required this.mtimeMs});

  final int size;
  final int mtimeMs;

  Map<String, dynamic> toJson() => {'s': size, 'm': mtimeMs};

  factory _ManifestEntry.fromJson(Map<String, dynamic> json) => _ManifestEntry(
        size: (json['s'] as num?)?.toInt() ?? 0,
        mtimeMs: (json['m'] as num?)?.toInt() ?? 0,
      );
}

class WorkspaceMirror {
  WorkspaceMirror({
    required this.safUri,
    SafClient? safClient,
    File? stateFile,
  })  : _saf = safClient ?? SafClient(),
        _stateFile = stateFile;

  final String safUri;

  /// 可选的 manifest 持久化文件（会话跨工具调用时用；一次性执行可传 null）。
  final File? _stateFile;
  final SafClient _saf;

  static const Set<String> skipDirNames = {
    '.git', '__pycache__', 'node_modules', '.dart_tool', '.gradle',
    '.idea', '.vscode', 'build', 'dist', 'venv', '.venv',
  };

  static const int maxFileBytes = 20 * 1024 * 1024;
  static const int maxFilesPerDir = 500;
  static const int maxTotalFiles = 2000;
  static const int maxTotalBytes = 80 * 1024 * 1024;
  static const int maxUploadFiles = 500;

  Map<String, _ManifestEntry> _manifest = <String, _ManifestEntry>{};
  int _lastSyncAtMs = 0;
  bool _loaded = false;

  bool get enabled => safUri.isNotEmpty;

  Future<void> _load() async {
    if (_loaded) return;
    _loaded = true;
    final f = _stateFile;
    if (f == null || !f.existsSync()) return;
    try {
      final obj = jsonDecode(await f.readAsString());
      if (obj is! Map) return;
      _lastSyncAtMs = (obj['syncedAtMs'] as num?)?.toInt() ?? 0;
      final entries = obj['entries'];
      if (entries is Map) {
        final result = <String, _ManifestEntry>{};
        entries.forEach((k, v) {
          if (v is Map) {
            result[k.toString()] =
                _ManifestEntry.fromJson(Map<String, dynamic>.from(v));
          }
        });
        _manifest = result;
      }
    } catch (_) {}
  }

  Future<void> _save() async {
    final f = _stateFile;
    if (f == null) return;
    try {
      await f.parent.create(recursive: true);
      await f.writeAsString(jsonEncode({
        'syncedAtMs': _lastSyncAtMs,
        'entries': _manifest.map((k, v) => MapEntry(k, v.toJson())),
      }));
    } catch (_) {}
  }

  /// 把 SAF 工作区增量拉到 [workdir]。
  Future<MirrorStats> syncIn(Directory workdir) async {
    final stats = MirrorStats();
    if (!enabled) return stats;
    await _load();
    final next = <String, _ManifestEntry>{};
    await workdir.create(recursive: true);
    await _walkIn('', workdir, next, stats);
    _manifest = next;
    _lastSyncAtMs = DateTime.now().millisecondsSinceEpoch;
    await _save();
    return stats;
  }

  Future<void> _walkIn(
    String relDir,
    Directory localDir,
    Map<String, _ManifestEntry> next,
    MirrorStats stats,
  ) async {
    if (stats.truncated) return;
    final segments = relDir.isEmpty ? 0 : relDir.split('/').length;
    if (segments > 12) {
      stats.truncated = true;
      stats.notes.add('目录层级超过 12 层，已跳过 $relDir');
      return;
    }

    List<SafFileEntry> entries;
    try {
      entries = await _saf.listFiles(safUri, relDir.isEmpty ? null : relDir);
    } catch (e) {
      stats.failed++;
      stats.notes.add('列目录失败: ${relDir.isEmpty ? '/' : relDir} — $e');
      return;
    }

    if (entries.length > maxFilesPerDir) {
      stats.notes.add('目录 ${relDir.isEmpty ? '/' : relDir} 有 ${entries.length} 条，'
          '只同步前 $maxFilesPerDir 条');
    }

    var count = 0;
    for (final entry in entries) {
      if (stats.truncated) return;
      if (++count > maxFilesPerDir) break;

      final rel = relDir.isEmpty ? entry.name : '$relDir/${entry.name}';
      if (entry.isDirectory) {
        if (skipDirNames.contains(entry.name)) continue;
        await _walkIn(rel, Directory('${localDir.path}/${entry.name}'), next, stats);
        continue;
      }

      if (next.length >= maxTotalFiles) {
        stats.truncated = true;
        stats.notes.add('文件总数超过 $maxTotalFiles，其余未同步');
        return;
      }
      if (entry.size > maxFileBytes) {
        stats.skipped++;
        stats.notes.add('跳过 $rel（${_mb(entry.size)} > 20MB）');
        continue;
      }

      final mtimeMs = entry.lastModified.millisecondsSinceEpoch;
      next[rel] = _ManifestEntry(size: entry.size, mtimeMs: mtimeMs);
      final local = File('${localDir.path}/${entry.name}');
      final prev = _manifest[rel];
      if (prev != null &&
          prev.size == entry.size &&
          prev.mtimeMs == mtimeMs &&
          local.existsSync() &&
          local.lengthSync() == entry.size) {
        stats.skipped++;
        continue;
      }

      try {
        // readFileBytes 对空文件返回 null，这里单独处理，避免漏掉空的 __init__.py 等
        if (entry.size == 0) {
          await local.parent.create(recursive: true);
          await local.writeAsBytes(const <int>[]);
          stats.downloaded++;
          continue;
        }
        final bytes = await _saf.readFileBytes(safUri, rel);
        if (bytes == null) {
          stats.skipped++;
          continue;
        }
        if (stats.bytesIn + bytes.length > maxTotalBytes) {
          stats.truncated = true;
          stats.notes.add('累计同步超过 80MB，其余未同步');
          return;
        }
        await local.parent.create(recursive: true);
        await local.writeAsBytes(bytes, flush: false);
        stats.downloaded++;
        stats.bytesIn += bytes.length;
      } catch (e) {
        stats.failed++;
        stats.notes.add('读取 $rel 失败: $e');
      }
    }
  }

  /// 把沙箱里新增/修改的文件增量回写 SAF。
  ///
  /// [outputDir] 非空时，仅对「沙箱新建」的文件加该前缀；被修改的已有文件
  /// 仍写回原路径，避免把镜像副本重复堆到输出目录。
  Future<MirrorStats> syncOut(Directory workdir, {String outputDir = ''}) async {
    final stats = MirrorStats();
    if (!enabled || !workdir.existsSync()) return stats;
    await _load();

    // 重新列一次 SAF 当前状态，用于发现执行期间的外部修改。
    final current = <String, int>{};
    await _collectCurrent('', current, stats);

    final files = workdir.listSync(recursive: true).whereType<File>().toList()
      ..sort((a, b) => a.path.compareTo(b.path));

    for (final file in files) {
      if (stats.uploaded >= maxUploadFiles) {
        stats.notes.add('回写文件数超过 $maxUploadFiles，其余未回写');
        break;
      }
      final rel = file.path
          .substring(workdir.path.length + 1)
          .replaceAll('\\', '/');
      if (_isIgnored(rel)) continue;

      final size = file.lengthSync();
      if (size > maxFileBytes) {
        stats.notes.add('跳过回写 $rel（${_mb(size)} > 20MB）');
        continue;
      }

      final prev = _manifest[rel];
      final localMtime = file.lastModifiedSync().millisecondsSinceEpoch;
      final changed =
          prev == null || prev.size != size || localMtime > _lastSyncAtMs;
      if (!changed) continue;

      final safMtime = current[rel];
      final externallyChanged =
          safMtime != null && (prev == null || safMtime != prev.mtimeMs);
      final isNewLocal = prev == null;

      var target = rel;
      if (isNewLocal && outputDir.isNotEmpty) {
        target = '$outputDir/$rel';
      }
      if (externallyChanged) {
        stats.conflicts++;
        target = _conflictPath(target);
        stats.notes.add('工作区文件 $rel 在运行期间被外部修改，结果另存为 $target');
      }

      try {
        await _saf.writeFileBytes(safUri, target, file.readAsBytesSync());
        stats.uploaded++;
        stats.bytesOut += size;
        stats.uploadedPaths.add(target);
        stats.uploadedSources.add(rel);
        _manifest[rel] = _ManifestEntry(size: size, mtimeMs: 0);
      } catch (e) {
        stats.failed++;
        stats.notes.add('回写 $target 失败: $e');
      }
    }
    await _save();
    return stats;
  }

  Future<void> _collectCurrent(
    String relDir,
    Map<String, int> out,
    MirrorStats stats,
  ) async {
    if (out.length >= maxTotalFiles) return;
    List<SafFileEntry> entries;
    try {
      entries = await _saf.listFiles(safUri, relDir.isEmpty ? null : relDir);
    } catch (_) {
      return;
    }
    var count = 0;
    for (final entry in entries) {
      if (++count > maxFilesPerDir || out.length >= maxTotalFiles) return;
      final rel = relDir.isEmpty ? entry.name : '$relDir/${entry.name}';
      if (entry.isDirectory) {
        if (skipDirNames.contains(entry.name)) continue;
        await _collectCurrent(rel, out, stats);
      } else {
        out[rel] = entry.lastModified.millisecondsSinceEpoch;
      }
    }
  }

  static bool _isIgnored(String rel) {
    final parts = rel.split('/');
    if (parts.any(skipDirNames.contains)) return true;
    if (parts.last.endsWith('.pyc')) return true;
    if (parts.last == '.pocket_mirror.json') return true;
    return false;
  }

  static String _conflictPath(String rel) {
    final slash = rel.lastIndexOf('/');
    final dir = slash >= 0 ? rel.substring(0, slash + 1) : '';
    final name = slash >= 0 ? rel.substring(slash + 1) : rel;
    final dot = name.lastIndexOf('.');
    final base = dot > 0 ? name.substring(0, dot) : name;
    final ext = dot > 0 ? name.substring(dot) : '';
    final stamp = DateTime.now().millisecondsSinceEpoch;
    return '$dir$base.pocket-conflict-$stamp$ext';
  }

  static String _mb(int bytes) =>
      '${(bytes / 1024 / 1024).toStringAsFixed(1)}MB';
}
