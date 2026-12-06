import 'package:xml/xml.dart';

import 'ooxml_package.dart';

/// DOCX 的定点读取与修改。
///
/// 只改 `word/document.xml` 中目标段落的 `w:t`，不重建整份文档。
class DocxPatcher {
  static const _headingNames = {
    'title', 'heading1', 'heading2', 'heading3', 'heading4', 'heading5', 'heading6', 'subtitle'
  };

  static Map<String, dynamic> inspect(OoxmlPackage pkg, {int maxBlocks = 300}) {
    final doc = _document(pkg);
    final body = doc.findAllElements('w:body').firstOrNull;
    if (body == null) throw StateError('DOCX 缺少 w:body');

    final blocks = <Map<String, dynamic>>[];
    var pIndex = 0;
    var tIndex = 0;
    for (final child in body.childElements) {
      if (child.localName == 'p') {
        final text = _paragraphText(child);
        final style = _paragraphStyle(child);
        final isHeading = _headingNames.contains(style.replaceAll(' ', '').toLowerCase());
        blocks.add({
          'id': 'p$pIndex',
          'type': isHeading ? 'heading' : 'paragraph',
          'style': style,
          'text': _truncate(text, 600),
        });
        pIndex++;
      } else if (child.localName == 'tbl') {
        final rows = <List<String>>[];
        var r = 0;
        for (final tr in child.findElements('w:tr')) {
          final cells = <String>[];
          for (final tc in tr.findElements('w:tc')) {
            cells.add(_truncate(_cellText(tc), 200));
          }
          rows.add(cells);
          r++;
        }
        blocks.add({
          'id': 't$tIndex',
          'type': 'table',
          'rows': rows.take(50).toList(),
          'rowCount': r,
        });
        tIndex++;
      }
      if (blocks.length >= maxBlocks) break;
    }
    return {'kind': 'docx', 'blocks': blocks};
  }

  static String readTarget(OoxmlPackage pkg, String target) {
    final element = _resolve(pkg, target);
    if (element == null) throw StateError('找不到目标: $target');
    if (element.localName == 'p') return _paragraphText(element);
    if (element.localName == 'tc') return _cellText(element);
    throw StateError('目标不是可读文本节点: $target');
  }

  /// 支持的操作：
  /// - replace_text: target, old, new, replaceAll?
  /// - set_text: target, text
  /// - set_table_cell: target(tN.rR.cC), text
  /// - insert_paragraph_after: target(pN), text
  /// - delete_paragraph: target(pN)
  static Map<String, dynamic> patch(OoxmlPackage pkg, List<dynamic> operations) {
    final doc = _document(pkg);
    final body = doc.findAllElements('w:body').firstOrNull;
    if (body == null) throw StateError('DOCX 缺少 w:body');

    // 固定初始 ID → 节点，避免插入/删除导致后续 pN 漂移
    final paragraphs = <String, XmlElement>{};
    final tables = <String, XmlElement>{};
    var pIndex = 0;
    var tIndex = 0;
    for (final child in body.childElements) {
      if (child.localName == 'p') {
        paragraphs['p$pIndex'] = child;
        pIndex++;
      } else if (child.localName == 'tbl') {
        tables['t$tIndex'] = child;
        tIndex++;
      }
    }

    final results = <Map<String, dynamic>>[];
    for (final raw in operations) {
      if (raw is! Map) throw StateError('operation 必须是对象');
      final op = raw['op'] as String? ?? '';
      final target = raw['target'] as String? ?? '';
      switch (op) {
        case 'replace_text':
          final p = paragraphs[target] ?? _tableParagraph(tables, target);
          if (p == null) throw StateError('找不到目标: $target');
          final oldText = raw['old'] as String? ?? '';
          final newText = raw['new'] as String? ?? '';
          final all = raw['replaceAll'] == true;
          final count = _replaceInParagraph(p, oldText, newText, replaceAll: all);
          if (count == 0) throw StateError('目标中未找到要替换的文本: $oldText');
          results.add({'op': op, 'target': target, 'replaced': count});
          break;
        case 'set_text':
          final p = paragraphs[target] ?? _tableParagraph(tables, target);
          if (p == null) throw StateError('找不到目标: $target');
          _setParagraphText(p, raw['text'] as String? ?? '');
          results.add({'op': op, 'target': target});
          break;
        case 'set_table_cell':
          final tc = _tableCell(tables, target);
          if (tc == null) throw StateError('找不到表格单元格: $target');
          _setCellText(tc, raw['text'] as String? ?? '');
          results.add({'op': op, 'target': target});
          break;
        case 'insert_paragraph_after':
          final p = paragraphs[target];
          if (p == null) throw StateError('找不到目标: $target');
          final parent = p.parentElement;
          if (parent == null) throw StateError('目标没有父节点: $target');
          final clone = p.copy();
          _setParagraphText(clone, raw['text'] as String? ?? '');
          final idx = parent.childElements.toList().indexOf(p);
          parent.children.insert(idx + 1, clone);
          results.add({'op': op, 'target': target});
          break;
        case 'delete_paragraph':
          final p = paragraphs[target];
          if (p == null) throw StateError('找不到目标: $target');
          p.parent?.children.remove(p);
          results.add({'op': op, 'target': target});
          break;
        default:
          throw StateError('不支持的操作: $op');
      }
    }

    pkg.writeString('word/document.xml', doc.toXmlString());
    return {'kind': 'docx', 'operations': results};
  }

  static XmlDocument _document(OoxmlPackage pkg) {
    final xml = pkg.readString('word/document.xml');
    if (xml == null) throw StateError('DOCX 缺少 word/document.xml');
    return XmlDocument.parse(xml);
  }

  static String _paragraphText(XmlElement p) =>
      p.findAllElements('w:t').map((e) => e.innerText).join();

  static String _paragraphStyle(XmlElement p) {
    final pPr = p.findElements('w:pPr').firstOrNull;
    return pPr?.findElements('w:pStyle').firstOrNull?.getAttribute('w:val') ?? '';
  }

  static String _cellText(XmlElement tc) =>
      tc.findElements('w:p').map(_paragraphText).where((t) => t.isNotEmpty).join('\n');

  static String _truncate(String s, int max) =>
      s.length <= max ? s : '${s.substring(0, max)}…';

  static XmlElement? _tableCell(Map<String, XmlElement> tables, String target) {
    final m = RegExp(r'^t(\d+)\.r(\d+)\.c(\d+)$').firstMatch(target);
    if (m == null) return null;
    final table = tables['t${m.group(1)}'];
    final row = table?.findElements('w:tr').elementAtOrNull(int.parse(m.group(2)!));
    return row?.findElements('w:tc').elementAtOrNull(int.parse(m.group(3)!));
  }

  static XmlElement? _tableParagraph(Map<String, XmlElement> tables, String target) {
    final tc = _tableCell(tables, target);
    return tc?.findElements('w:p').firstOrNull;
  }

  static XmlElement? _resolve(OoxmlPackage pkg, String target) {
    final doc = _document(pkg);
    final body = doc.findAllElements('w:body').firstOrNull;
    if (body == null) return null;
    if (target.startsWith('p')) {
      final i = int.tryParse(target.substring(1));
      if (i == null) return null;
      return body.childElements.where((e) => e.localName == 'p').elementAtOrNull(i);
    }
    if (target.startsWith('t')) {
      final m = RegExp(r'^t(\d+)\.r(\d+)\.c(\d+)$').firstMatch(target);
      if (m == null) return null;
      final table = body.childElements.where((e) => e.localName == 'tbl').elementAtOrNull(int.parse(m.group(1)!));
      final row = table?.findElements('w:tr').elementAtOrNull(int.parse(m.group(2)!));
      return row?.findElements('w:tc').elementAtOrNull(int.parse(m.group(3)!));
    }
    return null;
  }

  /// 将段落文本整体替换，尽量保留第一个 run 的格式。
  static void _setParagraphText(XmlElement p, String text) {
    final nodes = p.findAllElements('w:t').toList();
    if (nodes.isEmpty) {
      final run = XmlElement(XmlName('w:r'));
      final t = XmlElement(XmlName('w:t'));
      t.innerText = text;
      run.children.add(t);
      p.children.add(run);
      return;
    }
    nodes.first.innerText = text;
    for (var i = 1; i < nodes.length; i++) {
      nodes[i].innerText = '';
    }
  }

  static void _setCellText(XmlElement tc, String text) {
    final p = tc.findElements('w:p').firstOrNull;
    if (p == null) {
      final para = XmlElement(XmlName('w:p'));
      final run = XmlElement(XmlName('w:r'));
      final t = XmlElement(XmlName('w:t'));
      t.innerText = text;
      run.children.add(t);
      para.children.add(run);
      tc.children.add(para);
      return;
    }
    _setParagraphText(p, text);
  }

  /// 返回替换次数。old 为空时不做替换。
  static int _replaceInParagraph(XmlElement p, String oldText, String newText, {bool replaceAll = false}) {
    if (oldText.isEmpty) return 0;
    final nodes = p.findAllElements('w:t').toList();
    if (nodes.isEmpty) return 0;

    final full = nodes.map((e) => e.innerText).join();
    final starts = <int>[];
    var searchFrom = 0;
    while (true) {
      final idx = full.indexOf(oldText, searchFrom);
      if (idx < 0) break;
      starts.add(idx);
      if (!replaceAll) break;
      searchFrom = idx + oldText.length;
    }
    if (starts.isEmpty) return 0;

    // 从后往前替换，前面替换不会影响后面的偏移。
    for (final start in starts.reversed) {
      _replaceRange(nodes, full, start, start + oldText.length, newText);
    }
    return starts.length;
  }

  static void _replaceRange(
    List<XmlElement> nodes,
    String full,
    int start,
    int end,
    String replacement,
  ) {
    var offset = 0;
    int? firstIndex;
    int? lastIndex;
    var firstLocalStart = 0;
    var lastLocalEnd = 0;
    for (var i = 0; i < nodes.length; i++) {
      final text = nodes[i].innerText;
      final nodeStart = offset;
      final nodeEnd = offset + text.length;
      if (firstIndex == null && start < nodeEnd) {
        firstIndex = i;
        firstLocalStart = start - nodeStart;
      }
      if (start < nodeEnd && end <= nodeEnd && end > nodeStart) {
        lastIndex = i;
        lastLocalEnd = end - nodeStart;
        break;
      }
      offset = nodeEnd;
    }
    if (firstIndex == null || lastIndex == null) return;

    final firstText = nodes[firstIndex].innerText;
    final lastText = nodes[lastIndex].innerText;
    if (firstIndex == lastIndex) {
      nodes[firstIndex].innerText =
          firstText.substring(0, firstLocalStart) + replacement + firstText.substring(lastLocalEnd);
    } else {
      nodes[firstIndex].innerText = firstText.substring(0, firstLocalStart) + replacement;
      for (var i = firstIndex + 1; i < lastIndex; i++) {
        nodes[i].innerText = '';
      }
      nodes[lastIndex].innerText = lastText.substring(lastLocalEnd);
    }
  }
}
