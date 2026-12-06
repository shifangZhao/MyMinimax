import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';

enum OoxmlKind { docx, xlsx, pptx }

/// 一个只做“定点修改”的 OOXML 包。
///
/// 读入时保留 zip 中的所有 entry；修改时只替换目标 XML part，
/// 其余文件（图片、主题、关系、页眉页脚等）原样保留。
class OoxmlPackage {
  OoxmlPackage._(this._archive, this.kind);

  final Archive _archive;
  final OoxmlKind kind;

  static const maxBytes = 30 * 1024 * 1024;

  static OoxmlPackage? tryOpen(Uint8List bytes) {
    if (bytes.length > maxBytes) return null;
    try {
      final archive = ZipDecoder().decodeBytes(bytes);
      final names = archive.files.where((f) => f.isFile).map((f) => f.name).toSet();
      final kind = names.contains('word/document.xml')
          ? OoxmlKind.docx
          : names.contains('xl/workbook.xml')
              ? OoxmlKind.xlsx
              : names.contains('ppt/presentation.xml')
                  ? OoxmlKind.pptx
                  : null;
      if (kind == null) return null;
      return OoxmlPackage._(archive, kind);
    } catch (_) {
      return null;
    }
  }

  bool contains(String name) => _archive.find(name) != null;

  Iterable<String> get fileNames =>
      _archive.files.where((f) => f.isFile).map((f) => f.name);

  Uint8List? readBytes(String name) {
    final file = _archive.find(name);
    if (file == null || !file.isFile) return null;
    return Uint8List.fromList(file.content as List<int>);
  }

  String? readString(String name) {
    final bytes = readBytes(name);
    if (bytes == null) return null;
    return utf8.decode(bytes, allowMalformed: true);
  }

  void writeBytes(String name, List<int> bytes) {
    final old = _archive.find(name);
    if (old != null) _archive.removeFile(old);
    _archive.addFile(ArchiveFile.bytes(name, bytes));
  }

  void writeString(String name, String content) {
    writeBytes(name, utf8.encode(content));
  }

  Uint8List save() {
    // archive 包会保留原始压缩数据；不重新构造 entry 时，
    // 未修改的 part 可能被按“已压缩内容”再次写入，导致 Excel 打不开。
    final normalized = Archive();
    for (final file in _archive.files) {
      if (!file.isFile) continue;
      final content = file.content;
      final bytes = content == null ? <int>[] : List<int>.from(content as List<int>);
      normalized.addFile(ArchiveFile.bytes(file.name, bytes));
    }
    final encoded = ZipEncoder().encode(normalized);
    return Uint8List.fromList(encoded);
  }
}
