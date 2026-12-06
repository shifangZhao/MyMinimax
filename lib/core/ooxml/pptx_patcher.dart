import 'package:xml/xml.dart';

import 'ooxml_package.dart';

/// PPTX 的定点读取与文本修改。
///
/// 只改目标 slide 中目标 shape 的 `a:t`，主题、版式、动画、
/// 其他 shape 和 media 均保持原样。
class PptxPatcher {
  static Map<String, dynamic> inspect(OoxmlPackage pkg, {int maxShapes = 60}) {
    final slides = _slidePaths(pkg);
    final result = <Map<String, dynamic>>[];
    for (var i = 0; i < slides.length; i++) {
      final xml = pkg.readString(slides[i]);
      if (xml == null) continue;
      final doc = XmlDocument.parse(xml);
      final shapes = <Map<String, dynamic>>[];
      String? title;
      var shapeIndex = 0;
      for (final sp in doc.findAllElements('p:sp')) {
        if (shapes.length >= maxShapes) break;
        final cNvPr = sp.findElements('p:nvSpPr').firstOrNull?.findElements('p:cNvPr').firstOrNull;
        final id = cNvPr?.getAttribute('id') ?? '${++shapeIndex}';
        final name = cNvPr?.getAttribute('name') ?? 'Shape $shapeIndex';
        final text = sp.findAllElements('a:t').map((e) => e.innerText).join();
        if (text.trim().isEmpty) continue;
        final ph = sp.findElements('p:nvSpPr').firstOrNull?.findElements('p:ph').firstOrNull;
        final phType = ph?.getAttribute('type') ?? '';
        if (title == null && (phType == 'title' || phType == 'ctrTitle')) title = text;
        shapes.add({
          'id': 's${i + 1}.sh$id',
          'name': name,
          'text': _truncate(text, 500),
          if (phType.isNotEmpty) 'placeholder': phType,
        });
      }
      result.add({
        'slide': i + 1,
        'title': title == null ? '' : _truncate(title, 200),
        'shapes': shapes,
      });
    }
    return {'kind': 'pptx', 'slides': result};
  }

  static String readTarget(OoxmlPackage pkg, String target) {
    final resolved = _resolve(pkg, target);
    if (resolved == null) throw StateError('找不到目标: $target');
    return resolved.shape.findAllElements('a:t').map((e) => e.innerText).join();
  }

  /// 支持 set_slide_text: {target: "s2.sh5", text: "..."}
  /// set_notes: {target: "s2", text: "..."}
  static Map<String, dynamic> patch(OoxmlPackage pkg, List<dynamic> operations) {
    final slides = _slidePaths(pkg);
    final results = <Map<String, dynamic>>[];

    for (final raw in operations) {
      if (raw is! Map) throw StateError('operation 必须是对象');
      final op = raw['op'] as String? ?? '';
      final target = raw['target'] as String? ?? '';
      if (op == 'set_slide_text') {
        final resolved = _resolve(pkg, target);
        if (resolved == null) throw StateError('找不到目标: $target');
        _setShapeText(resolved.shape, raw['text'] as String? ?? '');
        pkg.writeString(resolved.path, resolved.doc.toXmlString());
        results.add({'op': op, 'target': target});
      } else if (op == 'set_notes') {
        final slideNum = int.tryParse(target.replaceAll(RegExp(r'[^0-9]'), ''));
        if (slideNum == null || slideNum < 1 || slideNum > slides.length) {
          throw StateError('找不到幻灯片: $target');
        }
        final notesPath = 'ppt/notesSlides/notesSlide$slideNum.xml';
        if (!pkg.contains(notesPath)) throw StateError('该幻灯片没有备注页: $target');
        final doc = _doc(pkg, notesPath);
        final texts = doc.findAllElements('a:t').toList();
        if (texts.isEmpty) throw StateError('备注页没有可编辑文本');
        texts.first.innerText = raw['text'] as String? ?? '';
        for (var i = 1; i < texts.length; i++) {
          texts[i].innerText = '';
        }
        pkg.writeString(notesPath, doc.toXmlString());
        results.add({'op': op, 'target': target});
      } else {
        throw StateError('不支持的操作: $op');
      }
    }
    return {'kind': 'pptx', 'operations': results};
  }

  static void _setShapeText(XmlElement shape, String text) {
    final paragraphs = shape.findAllElements('a:p').toList();
    if (paragraphs.isEmpty) {
      final body = shape.findElements('p:txBody').firstOrNull;
      if (body == null) throw StateError('目标 shape 没有文本框');
      final p = XmlElement(XmlName('a:p'));
      final r = XmlElement(XmlName('a:r'));
      final t = XmlElement(XmlName('a:t'))..innerText = text;
      r.children.add(t);
      p.children.add(r);
      body.children.add(p);
      return;
    }

    final first = paragraphs.first;
    final runs = first.findAllElements('a:r').toList();
    if (runs.isEmpty) {
      final t = XmlElement(XmlName('a:t'))..innerText = text;
      final r = XmlElement(XmlName('a:r'));
      r.children.add(t);
      first.children.add(r);
    } else {
      final texts = runs.expand((r) => r.findElements('a:t')).toList();
      if (texts.isEmpty) {
        final t = XmlElement(XmlName('a:t'))..innerText = text;
        runs.first.children.add(t);
      } else {
        texts.first.innerText = text;
        for (var i = 1; i < texts.length; i++) {
          texts[i].innerText = '';
        }
      }
    }
    for (var i = 1; i < paragraphs.length; i++) {
      paragraphs[i].parent?.children.remove(paragraphs[i]);
    }
  }

  static XmlDocument _doc(OoxmlPackage pkg, String path) {
    final xml = pkg.readString(path);
    if (xml == null) throw StateError('缺少 $path');
    return XmlDocument.parse(xml);
  }

  static _ResolvedShape? _resolve(OoxmlPackage pkg, String target) {
    final m = RegExp(r'^s(\d+)\.sh(.+)$').firstMatch(target);
    if (m == null) return null;
    final slides = _slidePaths(pkg);
    final slideNum = int.parse(m.group(1)!);
    if (slideNum < 1 || slideNum > slides.length) return null;
    final path = slides[slideNum - 1];
    final doc = _doc(pkg, path);
    final shapeId = m.group(2)!;
    for (final sp in doc.findAllElements('p:sp')) {
      final cNvPr = sp.findElements('p:nvSpPr').firstOrNull?.findElements('p:cNvPr').firstOrNull;
      if (cNvPr?.getAttribute('id') == shapeId) {
        return _ResolvedShape(path, doc, sp);
      }
    }
    return null;
  }

  static List<String> _slidePaths(OoxmlPackage pkg) {
    final paths = pkg.fileNames
        .where((name) => RegExp(r'^ppt/slides/slide\d+\.xml$').hasMatch(name))
        .toList()
      ..sort((a, b) {
        final an = int.tryParse(a.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0;
        final bn = int.tryParse(b.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0;
        return an.compareTo(bn);
      });
    return paths;
  }

  static String _truncate(String s, int max) => s.length <= max ? s : '${s.substring(0, max)}…';
}

class _ResolvedShape {
  _ResolvedShape(this.path, this.doc, this.shape);
  final String path;
  final XmlDocument doc;
  final XmlElement shape;
}
