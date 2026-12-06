import 'package:xml/xml.dart';

import 'ooxml_package.dart';

/// XLSX 的定点读取与单元格修改。
///
/// 只改目标 worksheet 的目标 `<c>`，sharedStrings 变化时新增条目，
/// 不重排、不重建工作簿。
class XlsxPatcher {
  static Map<String, dynamic> inspect(OoxmlPackage pkg, {int maxCells = 300}) {
    final sheets = _sheets(pkg);
    final result = <Map<String, dynamic>>[];
    for (final sheet in sheets) {
      final xml = pkg.readString(sheet.path);
      if (xml == null) continue;
      final doc = XmlDocument.parse(xml);
      final strings = _sharedStrings(pkg);
      final cells = <Map<String, dynamic>>[];
      var truncated = false;
      for (final row in doc.findAllElements('row')) {
        for (final c in row.findAllElements('c')) {
          if (cells.length >= maxCells) {
            truncated = true;
            break;
          }
          final ref = c.getAttribute('r') ?? '';
          final value = _cellValue(c, strings);
          final formula = c.findElements('f').firstOrNull?.innerText;
          if (value.isEmpty && (formula == null || formula.isEmpty)) continue;
          cells.add({
            'ref': ref,
            if (value.isNotEmpty) 'value': _truncate(value, 300),
            if (formula != null && formula.isNotEmpty) 'formula': '=$formula',
          });
        }
        if (truncated) break;
      }
      final dimension = doc.rootElement.findElements('dimension').firstOrNull?.getAttribute('ref');
      result.add({
        'name': sheet.name,
        'range': dimension ?? '',
        'cells': cells,
        if (truncated) 'truncated': true,
      });
    }
    return {'kind': 'xlsx', 'sheets': result};
  }

  static String readRange(OoxmlPackage pkg, String target) {
    final parsed = _parseTarget(target);
    final sheets = _sheets(pkg);
    final sheet = sheets.firstWhere((s) => s.name == parsed.sheet, orElse: () => throw StateError('找不到工作表: ${parsed.sheet}'));
    final xml = pkg.readString(sheet.path);
    if (xml == null) throw StateError('工作表内容缺失: ${parsed.sheet}');
    final doc = XmlDocument.parse(xml);
    final strings = _sharedStrings(pkg);

    final (startCol, startRow) = _splitRef(parsed.rangeStart);
    if (parsed.rangeEnd == null) {
      final cell = _findCell(doc, startRow, startCol);
      return cell == null ? '' : _cellValue(cell, strings);
    }
    final (endCol, endRow) = _splitRef(parsed.rangeEnd!);
    final rows = <String>[];
    for (var r = startRow; r <= endRow; r++) {
      final cells = <String>[];
      for (var c = startCol; c <= endCol; c++) {
        cells.add(_findCell(doc, r, c) == null ? '' : _cellValue(_findCell(doc, r, c)!, strings));
      }
      rows.add(cells.join('\t'));
    }
    return rows.join('\n');
  }

  /// 支持 set_cell: {target: "Sheet1!B2", value: "..."/123/true, formula?: "SUM(...)"}
  /// set_range: {target: "Sheet1!A1:C3", values: [[...]]}
  static Map<String, dynamic> patch(OoxmlPackage pkg, List<dynamic> operations) {
    final sheets = _sheets(pkg);
    final changedSheets = <String>{};
    var sharedChanged = false;
    final results = <Map<String, dynamic>>[];
    final useSharedStrings = pkg.contains('xl/sharedStrings.xml');
    final strings = useSharedStrings ? _sharedStringsDoc(pkg) : null;

    for (final raw in operations) {
      if (raw is! Map) throw StateError('operation 必须是对象');
      final op = raw['op'] as String? ?? '';
      final target = raw['target'] as String? ?? '';
      if (op != 'set_cell' && op != 'set_range') {
        throw StateError('不支持的操作: $op');
      }

      final parsed = _parseTarget(target);
      final sheet = sheets.firstWhere((s) => s.name == parsed.sheet, orElse: () => throw StateError('找不到工作表: ${parsed.sheet}'));
      final xml = pkg.readString(sheet.path);
      if (xml == null) throw StateError('工作表内容缺失: ${parsed.sheet}');
      final doc = XmlDocument.parse(xml);

      if (op == 'set_cell') {
        _setCell(doc, strings, parsed.rangeStart, raw);
        if (useSharedStrings) sharedChanged = true;
        results.add({'op': op, 'target': target});
      } else {
        final values = raw['values'];
        if (values is! List || values.isEmpty) throw StateError('set_range 需要 values 二维数组');
        final (startCol, startRow) = _splitRef(parsed.rangeStart);
        for (var r = 0; r < values.length; r++) {
          final row = values[r];
          if (row is! List) continue;
          for (var c = 0; c < row.length; c++) {
            _setCell(doc, strings, _ref(startCol + c, startRow + r), {'value': row[c]});
          }
        }
        if (useSharedStrings) sharedChanged = true;
        results.add({'op': op, 'target': target});
      }

      pkg.writeString(sheet.path, doc.toXmlString());
      changedSheets.add(sheet.path);
    }

    if (sharedChanged && strings != null) {
      pkg.writeString('xl/sharedStrings.xml', strings.toXmlString());
    }
    return {'kind': 'xlsx', 'operations': results, 'sheets': changedSheets.toList()};
  }

  static void _setCell(XmlDocument sheetDoc, XmlDocument? strings, String ref, Map raw) {
    final (col, row) = _splitRef(ref);
    final root = sheetDoc.rootElement;
    final sheetData = root.findElements('sheetData').firstOrNull ??
        (() {
          final e = XmlElement(XmlName('sheetData'));
          root.children.add(e);
          return e;
        })();

    var rowEl = sheetData.findElements('row').where((e) => e.getAttribute('r') == '$row').firstOrNull;
    if (rowEl == null) {
      rowEl = XmlElement(XmlName('row'))..setAttribute('r', '$row');
      final rows = sheetData.findElements('row').toList();
      final idx = rows.indexWhere((e) => (int.tryParse(e.getAttribute('r') ?? '') ?? 0) > row);
      if (idx < 0) {
        sheetData.children.add(rowEl);
      } else {
        final pos = sheetData.children.indexOf(rows[idx]);
        sheetData.children.insert(pos, rowEl);
      }
    }

    var cell = rowEl.findElements('c').where((e) => e.getAttribute('r') == ref).firstOrNull;
    if (cell == null) {
      cell = XmlElement(XmlName('c'))..setAttribute('r', ref);
      final cells = rowEl.findElements('c').toList();
      final idx = cells.indexWhere((e) => _colNum(e.getAttribute('r') ?? '') > col);
      if (idx < 0) {
        rowEl.children.add(cell);
      } else {
        final pos = rowEl.children.indexOf(cells[idx]);
        rowEl.children.insert(pos, cell);
      }
    }

    // 清掉旧内容和公式，保留样式属性 s
    cell.children.removeWhere(
      (e) => e is XmlElement && (e.localName == 'v' || e.localName == 'f' || e.localName == 'is'),
    );

    final formula = raw['formula'];
    if (formula is String && formula.isNotEmpty) {
      cell.setAttribute('t', 'n');
      final f = XmlElement(XmlName('f'))..innerText = formula.startsWith('=') ? formula.substring(1) : formula;
      cell.children.add(f);
      cell.children.add(XmlElement(XmlName('v'))..innerText = '0');
      return;
    }

    final value = raw['value'];
    if (value is bool) {
      cell.setAttribute('t', 'b');
      cell.children.add(XmlElement(XmlName('v'))..innerText = value ? '1' : '0');
      return;
    }
    if (value is num) {
      cell.setAttribute('t', 'n');
      cell.children.add(XmlElement(XmlName('v'))..innerText = value.toString());
      return;
    }

    final text = value?.toString() ?? '';
    if (strings == null) {
      cell.setAttribute('t', 'inlineStr');
      final inline = XmlElement(XmlName('is'));
      final t = XmlElement(XmlName('t'))..setAttribute('xml:space', 'preserve')..innerText = text;
      inline.children.add(t);
      cell.children.add(inline);
      return;
    }
    final index = _appendSharedString(strings, text);
    cell.setAttribute('t', 's');
    cell.children.add(XmlElement(XmlName('v'))..innerText = '$index');
  }

  static int _appendSharedString(XmlDocument strings, String text) {
    final sst = strings.rootElement;
    final list = sst.findElements('si').toList();
    final si = XmlElement(XmlName('si'));
    final t = XmlElement(XmlName('t'))..setAttribute('xml:space', 'preserve')..innerText = text;
    si.children.add(t);
    sst.children.add(si);
    sst.setAttribute('count', '${(int.tryParse(sst.getAttribute('count') ?? '') ?? list.length) + 1}');
    sst.setAttribute('uniqueCount', '${list.length + 1}');
    return list.length;
  }

  static XmlDocument _sharedStringsDoc(OoxmlPackage pkg) {
    final xml = pkg.readString('xl/sharedStrings.xml');
    if (xml != null) return XmlDocument.parse(xml);
    return XmlDocument.parse(
      '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
      '<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" count="0" uniqueCount="0"></sst>',
    );
  }

  static List<String> _sharedStrings(OoxmlPackage pkg) {
    final xml = pkg.readString('xl/sharedStrings.xml');
    if (xml == null) return [];
    try {
      return XmlDocument.parse(xml)
          .findAllElements('si')
          .map((si) => si.findAllElements('t').map((t) => t.innerText).join())
          .toList();
    } catch (_) {
      return [];
    }
  }

  static String _cellValue(XmlElement c, List<String> strings) {
    final t = c.getAttribute('t');
    if (t == 's') {
      final idx = int.tryParse(c.findElements('v').firstOrNull?.innerText ?? '');
      if (idx != null && idx >= 0 && idx < strings.length) return strings[idx];
      return '';
    }
    if (t == 'inlineStr') {
      return c.findAllElements('t').map((e) => e.innerText).join();
    }
    if (t == 'b') {
      return c.findElements('v').firstOrNull?.innerText == '1' ? 'TRUE' : 'FALSE';
    }
    return c.findElements('v').firstOrNull?.innerText ?? '';
  }

  static XmlElement? _findCell(XmlDocument doc, int row, int col) {
    final ref = _ref(col, row);
    for (final c in doc.findAllElements('c')) {
      if (c.getAttribute('r') == ref) return c;
    }
    return null;
  }

  static List<_Sheet> _sheets(OoxmlPackage pkg) {
    final wb = pkg.readString('xl/workbook.xml');
    if (wb == null) throw StateError('XLSX 缺少 xl/workbook.xml');
    final doc = XmlDocument.parse(wb);
    final relsXml = pkg.readString('xl/_rels/workbook.xml.rels');
    final rels = <String, String>{};
    if (relsXml != null) {
      for (final rel in XmlDocument.parse(relsXml).findAllElements('Relationship')) {
        final id = rel.getAttribute('Id');
        final target = rel.getAttribute('Target');
        if (id != null && target != null) rels[id] = target;
      }
    }
    final result = <_Sheet>[];
    for (final s in doc.findAllElements('sheet')) {
      final name = s.getAttribute('name') ?? 'Sheet${result.length + 1}';
      final rid = s.getAttribute('r:id') ?? '';
      var path = rels[rid];
      if (path == null) {
        path = 'worksheets/sheet${result.length + 1}.xml';
      }
      if (path.startsWith('/')) {
        path = path.substring(1);
      } else if (!path.startsWith('xl/')) {
        path = 'xl/$path';
      }
      result.add(_Sheet(name, path));
    }
    return result;
  }

  static _Target _parseTarget(String target) {
    final bang = target.indexOf('!');
    if (bang <= 0 || bang == target.length - 1) throw StateError('目标格式应为 Sheet1!A1');
    final sheet = target.substring(0, bang);
    final range = target.substring(bang + 1);
    final parts = range.split(':');
    return _Target(sheet, parts[0], parts.length > 1 ? parts[1] : null);
  }

  static (int, int) _splitRef(String ref) {
    final m = RegExp(r'^([A-Za-z]+)(\d+)$').firstMatch(ref.trim());
    if (m == null) throw StateError('无效单元格: $ref');
    return (_colNum(m.group(1)!), int.parse(m.group(2)!));
  }

  static int _colNum(String letters) {
    var n = 0;
    for (final c in letters.toUpperCase().codeUnits) {
      n = n * 26 + (c - 64);
    }
    return n - 1;
  }

  static String _ref(int col, int row) {
    var n = col + 1;
    var s = '';
    while (n > 0) {
      final rem = (n - 1) % 26;
      s = String.fromCharCode(65 + rem) + s;
      n = (n - 1) ~/ 26;
    }
    return '$s$row';
  }

  static String _truncate(String s, int max) => s.length <= max ? s : '${s.substring(0, max)}…';
}

class _Sheet {
  _Sheet(this.name, this.path);
  final String name;
  final String path;
}

class _Target {
  _Target(this.sheet, this.rangeStart, this.rangeEnd);
  final String sheet;
  final String rangeStart;
  final String? rangeEnd;
}
