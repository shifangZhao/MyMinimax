import 'dart:typed_data';

import 'docx_patcher.dart';
import 'ooxml_package.dart';
import 'pptx_patcher.dart';
import 'xlsx_patcher.dart';

class OoxmlPatchResult {
  OoxmlPatchResult(this.bytes, this.summary);
  final Uint8List bytes;
  final Map<String, dynamic> summary;
}

/// OOXML 文档的统一入口：读取结构、读目标内容、批量打补丁。
class OoxmlService {
  static OoxmlPackage open(Uint8List bytes) {
    final pkg = OoxmlPackage.tryOpen(bytes);
    if (pkg == null) {
      throw StateError('不是可识别的 DOCX/XLSX/PPTX，或文件超过 30MB');
    }
    return pkg;
  }

  static Map<String, dynamic> inspect(Uint8List bytes) {
    final pkg = open(bytes);
    switch (pkg.kind) {
      case OoxmlKind.docx:
        return DocxPatcher.inspect(pkg);
      case OoxmlKind.xlsx:
        return XlsxPatcher.inspect(pkg);
      case OoxmlKind.pptx:
        return PptxPatcher.inspect(pkg);
    }
  }

  static String read(Uint8List bytes, {String? target}) {
    final pkg = open(bytes);
    if (target == null || target.isEmpty) {
      return _wholeText(pkg);
    }
    switch (pkg.kind) {
      case OoxmlKind.docx:
        return DocxPatcher.readTarget(pkg, target);
      case OoxmlKind.xlsx:
        return XlsxPatcher.readRange(pkg, target);
      case OoxmlKind.pptx:
        return PptxPatcher.readTarget(pkg, target);
    }
  }

  static OoxmlPatchResult patch(Uint8List bytes, List<dynamic> operations) {
    if (operations.isEmpty) throw StateError('operations 不能为空');
    final pkg = open(bytes);
    final Map<String, dynamic> summary;
    switch (pkg.kind) {
      case OoxmlKind.docx:
        summary = DocxPatcher.patch(pkg, operations);
        break;
      case OoxmlKind.xlsx:
        summary = XlsxPatcher.patch(pkg, operations);
        break;
      case OoxmlKind.pptx:
        summary = PptxPatcher.patch(pkg, operations);
        break;
    }
    final out = pkg.save();

    // 写回前先重新打开，确认 zip 与目标 XML 仍然可解析。
    final check = OoxmlPackage.tryOpen(out);
    if (check == null) throw StateError('补丁后文件无法重新打开，已中止写入');
    inspect(out);

    return OoxmlPatchResult(out, {
      ...summary,
      'bytesBefore': bytes.length,
      'bytesAfter': out.length,
    });
  }

  static String _wholeText(OoxmlPackage pkg) {
    switch (pkg.kind) {
      case OoxmlKind.docx:
        final parts = <String>[];
        for (final name in ['word/document.xml', 'word/header1.xml', 'word/footer1.xml']) {
          final xml = pkg.readString(name);
          if (xml == null) continue;
          parts.add(_allText(xml));
        }
        return parts.join('\n');
      case OoxmlKind.xlsx:
        final outline = XlsxPatcher.inspect(pkg);
        final buf = StringBuffer();
        for (final sheet in (outline['sheets'] as List)) {
          buf.writeln('## ${sheet['name']} (${sheet['range']})');
          for (final cell in (sheet['cells'] as List)) {
            buf.writeln('${cell['ref']}\t${cell['value'] ?? cell['formula'] ?? ''}');
          }
        }
        return buf.toString();
      case OoxmlKind.pptx:
        final outline = PptxPatcher.inspect(pkg);
        final buf = StringBuffer();
        for (final slide in (outline['slides'] as List)) {
          buf.writeln('## Slide ${slide['slide']} ${slide['title'] ?? ''}');
          for (final shape in (slide['shapes'] as List)) {
            buf.writeln(shape['text']);
          }
        }
        return buf.toString();
    }
  }

  static String _allText(String xml) {
    final texts = RegExp(r'<w:t[^>]*>(.*?)</w:t>', dotAll: true)
        .allMatches(xml)
        .map((m) => m.group(1) ?? '')
        .join();
    return texts
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"');
  }
}
