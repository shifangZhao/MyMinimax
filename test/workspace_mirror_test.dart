import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pocketagent/core/python/workspace_mirror.dart';
import 'package:pocketagent/core/saf/saf_client.dart';

/// 用内存树模拟 SAF：listFiles 按路径前缀推导目录结构，读写都落在 map 里。
class _FakeSaf extends SafClient {
  final Map<String, List<int>> files = {};
  final Map<String, DateTime> mtimes = {};
  final List<String> writes = [];

  @override
  Future<List<SafFileEntry>> listFiles(String treeUri, String? relativePath) async {
    final prefix =
        (relativePath == null || relativePath.isEmpty) ? '' : '$relativePath/';
    final dirs = <String>{};
    final names = <String>{};
    for (final rel in files.keys) {
      if (!rel.startsWith(prefix)) continue;
      final rest = rel.substring(prefix.length);
      final idx = rest.indexOf('/');
      if (idx >= 0) {
        dirs.add(rest.substring(0, idx));
      } else {
        names.add(rest);
      }
    }
    return [
      for (final d in dirs)
        SafFileEntry(
          name: d,
          uri: 'fake://$prefix$d',
          isDirectory: true,
          lastModified: DateTime.fromMillisecondsSinceEpoch(0),
        ),
      for (final f in names)
        SafFileEntry(
          name: f,
          uri: 'fake://$prefix$f',
          isDirectory: false,
          size: files['$prefix$f']!.length,
          lastModified:
              mtimes['$prefix$f'] ?? DateTime.fromMillisecondsSinceEpoch(1000),
        ),
    ];
  }

  @override
  Future<Uint8List?> readFileBytes(String treeUri, String relativePath) async {
    final bytes = files[relativePath];
    return bytes == null ? null : Uint8List.fromList(bytes);
  }

  @override
  Future<void> writeFileBytes(
      String treeUri, String relativePath, Uint8List bytes) async {
    files[relativePath] = bytes.toList();
    mtimes[relativePath] = DateTime.now();
    writes.add(relativePath);
  }
}

void main() {
  late Directory workdir;

  setUp(() async {
    workdir = await Directory.systemTemp.createTemp('mirror_test_');
  });

  tearDown(() async {
    if (workdir.existsSync()) await workdir.delete(recursive: true);
  });

  test('syncIn 增量拷贝，跳过 .git', () async {
    final saf = _FakeSaf();
    saf.files['a.txt'] = [104, 105];
    saf.files['data/b.csv'] = [49, 50, 51];
    saf.files['.git/config'] = [120];
    final mirror = WorkspaceMirror(safUri: 'fake://root', safClient: saf);

    final first = await mirror.syncIn(workdir);
    expect(first.downloaded, 2);
    expect(File('${workdir.path}/a.txt').existsSync(), isTrue);
    expect(File('${workdir.path}/data/b.csv').existsSync(), isTrue);
    expect(File('${workdir.path}/.git/config').existsSync(), isFalse);

    final second = await mirror.syncIn(workdir);
    expect(second.downloaded, 0);
    expect(second.skipped, 2);
  });

  test('syncOut 回写新增与修改文件', () async {
    final saf = _FakeSaf();
    saf.files['a.txt'] = [104, 105];
    final mirror = WorkspaceMirror(safUri: 'fake://root', safClient: saf);
    await mirror.syncIn(workdir);

    File('${workdir.path}/a.txt').writeAsStringSync('hello');
    File('${workdir.path}/out/new.txt').createSync(recursive: true);
    File('${workdir.path}/out/new.txt').writeAsStringSync('new');

    final stats = await mirror.syncOut(workdir);
    expect(stats.uploaded, 2);
    expect(saf.files['a.txt'], 'hello'.codeUnits);
    expect(saf.files['out/new.txt'], 'new'.codeUnits);
  });

  test('外部修改冲突时另存，不覆盖 SAF 版本', () async {
    final saf = _FakeSaf();
    saf.files['a.txt'] = [104, 105];
    final mirror = WorkspaceMirror(safUri: 'fake://root', safClient: saf);
    await mirror.syncIn(workdir);

    // 模拟执行期间外部改了 a.txt
    saf.files['a.txt'] = [120, 120];
    saf.mtimes['a.txt'] = DateTime.now().add(const Duration(seconds: 5));
    File('${workdir.path}/a.txt').writeAsStringSync('python');

    final stats = await mirror.syncOut(workdir);
    expect(stats.conflicts, 1);
    expect(saf.files['a.txt'], [120, 120]);
    expect(
      saf.writes.any((p) => p.contains('a.pocket-conflict-')),
      isTrue,
    );
  });
}
