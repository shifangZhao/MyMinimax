import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pocketagent/core/ooxml/ooxml_service.dart';

void main() {
  test('docx inspect + set_text', () {
    final bytes = File('test/fixtures/ooxml/sample.docx').readAsBytesSync();
    final outline = OoxmlService.inspect(bytes);
    expect(outline['kind'], 'docx');
    final blocks = (outline['blocks'] as List).cast<Map>();
    expect(blocks, isNotEmpty);

    final para = blocks.firstWhere((b) => b['type'] == 'paragraph' && (b['text'] as String).isNotEmpty);
    final result = OoxmlService.patch(bytes, [
      {'op': 'set_text', 'target': para['id'], 'text': 'HELLO PATCH 中文'}
    ]);
    final after = OoxmlService.read(result.bytes, target: para['id'] as String);
    expect(after, 'HELLO PATCH 中文');
    expect(result.bytes.length, greaterThan(1000));
  });

  test('xlsx inspect + set_cell keeps other cells', () {
    final bytes = File('test/fixtures/ooxml/sample.xlsx').readAsBytesSync();
    final outline = OoxmlService.inspect(bytes);
    expect(outline['kind'], 'xlsx');
    final sheets = (outline['sheets'] as List).cast<Map>();
    final sheetName = sheets.first['name'] as String;
    final result = OoxmlService.patch(bytes, [
      {'op': 'set_cell', 'target': '$sheetName!B2', 'value': 'PATCHED 中文'},
      {'op': 'set_cell', 'target': '$sheetName!C3', 'value': 123.5},
      {'op': 'set_cell', 'target': '$sheetName!D4', 'value': true},
    ]);
    expect(OoxmlService.read(result.bytes, target: '$sheetName!B2'), contains('PATCHED'));
    expect(OoxmlService.read(result.bytes, target: '$sheetName!C3'), contains('123.5'));
    expect(OoxmlService.inspect(result.bytes)['kind'], 'xlsx');
  });

  test('xlsx inlineStr workbook without sharedStrings', () {
    final bytes = File('test/fixtures/ooxml/sample_en.xlsx').readAsBytesSync();
    final result = OoxmlService.patch(bytes, [
      {'op': 'set_cell', 'target': 'Sheet1!B2', 'value': 'AGENT_XLSX_OK'},
    ]);
    expect(OoxmlService.read(result.bytes, target: 'Sheet1!B2'), 'AGENT_XLSX_OK');
  });

  test('pptx inspect + set_slide_text', () {
    final bytes = File('test/fixtures/ooxml/sample.pptx').readAsBytesSync();
    final outline = OoxmlService.inspect(bytes);
    expect(outline['kind'], 'pptx');
    final slides = (outline['slides'] as List).cast<Map>();
    final withShape = slides.firstWhere((s) => (s['shapes'] as List).isNotEmpty);
    final shape = (withShape['shapes'] as List).first as Map;
    final result = OoxmlService.patch(bytes, [
      {'op': 'set_slide_text', 'target': shape['id'], 'text': 'PPT PATCH 中文'}
    ]);
    expect(OoxmlService.read(result.bytes, target: shape['id'] as String), 'PPT PATCH 中文');
  });
}
