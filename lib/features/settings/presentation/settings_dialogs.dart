import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:crop_your_image/crop_your_image.dart';
import '../../../app/app.dart';
import '../../../core/mcp/mcp_client.dart';

/// 头像裁剪对话框 — 全屏 + 1:1 正方形
class CropDialog extends StatefulWidget {
  const CropDialog({super.key, required this.imageBytes, required this.title});
  final Uint8List imageBytes;
  final String title;

  @override
  State<CropDialog> createState() => CropDialogState();
}

class CropDialogState extends State<CropDialog> {
  final _controller = CropController();
  bool _isCropping = false;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Scaffold(
      backgroundColor: isDark ? PixelTheme.darkBackground : Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        title: Text(widget.title, style: const TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.w600)),
        leading: IconButton(
          icon: const Icon(Icons.close, color: Colors.white),
          onPressed: () => Navigator.pop(context),
        ),
        actions: [
          if (_isCropping)
            const Padding(padding: EdgeInsets.all(16), child: SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white)))
          else
            IconButton(
              icon: const Icon(Icons.check, color: Colors.white),
              onPressed: () {
                setState(() => _isCropping = true);
                _controller.crop();
              },
            ),
        ],
      ),
      body: Crop(
        image: widget.imageBytes,
        controller: _controller,
        aspectRatio: 1.0,
        withCircleUi: false,
        interactive: true,
        maskColor: Colors.black87,
        onCropped: (result) {
          if (result is CropSuccess) {
            Navigator.pop(context, result.croppedImage);
          } else if (mounted) {
            setState(() => _isCropping = false);
          }
        },
      ),
    );
  }

}

// ═══════════════════════════════════════════
// MCP 服务器编辑表单 — JSON 模板模式
// ═══════════════════════════════════════════

const mcpJsonTemplate = '{\n'
    '  "name": "my-server",\n'
    '  "url": "https://mcp.example.com/mcp",\n'
    '  "description": "服务器用途说明",\n'
    '  "timeout": 30,\n'
    '  "headers": {\n'
    '    "Authorization": "Bearer xxx"\n'
    '  }\n'
    '}';

class McpServerSheet extends StatefulWidget {
  const McpServerSheet({super.key, required this.isDark, this.existing});
  final bool isDark;
  final Map<String, dynamic>? existing;

  @override
  State<McpServerSheet> createState() => McpServerSheetState();
}

class McpServerSheetState extends State<McpServerSheet> {
  late final TextEditingController _jsonCtrl;
  bool _testing = false;
  String? _testResult;

  bool get _isEditing => widget.existing != null;
  bool get _isDark => widget.isDark;

  @override
  void initState() {
    super.initState();
    final e = widget.existing;
    if (e != null) {
      final json = <String, dynamic>{
        'name': e['name'] ?? '',
        'url': e['url'] ?? '',
      };
      if ((e['description'] as String?)?.isNotEmpty == true) json['description'] = e['description'];
      json['timeout'] = e['timeout'] ?? 30;
      if (e['headers'] != null && (e['headers'] as Map).isNotEmpty) json['headers'] = e['headers'];
      _jsonCtrl = TextEditingController(text: _prettyJson(json));
    } else {
      _jsonCtrl = TextEditingController(text: mcpJsonTemplate);
    }
  }

  static String _prettyJson(Map<String, dynamic> json) => const JsonEncoder.withIndent('  ').convert(json);

  @override
  void dispose() {
    _jsonCtrl.dispose();
    super.dispose();
  }

  Map<String, dynamic>? _parseJson() {
    try { return jsonDecode(_jsonCtrl.text.trim()) as Map<String, dynamic>; }
    catch (_) { return null; }
  }

  @override
  Widget build(BuildContext context) {
    final textPrimary = _isDark ? PixelTheme.darkPrimaryText : PixelTheme.primaryText;
    final textSecondary = _isDark ? PixelTheme.darkSecondaryText : PixelTheme.secondaryText;

    return Padding(
      padding: EdgeInsets.only(left: 24, right: 24, top: 20, bottom: MediaQuery.of(context).viewInsets.bottom + 24),
      child: SingleChildScrollView(
        physics: const ClampingScrollPhysics(),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Center(child: Container(width: 36, height: 4, decoration: BoxDecoration(color: _isDark ? PixelTheme.darkBorderDefault : PixelTheme.border, borderRadius: BorderRadius.circular(2)))),
          const SizedBox(height: 16),
          Row(children: [
            Expanded(child: Text(_isEditing ? '编辑 MCP 服务器' : '添加 MCP 服务器', style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600, color: textPrimary))),
            InkWell(
              borderRadius: BorderRadius.circular(20),
              onTap: () => Navigator.of(context).pop(),
              child: Container(width: 36, height: 36, decoration: BoxDecoration(color: textSecondary.withValues(alpha: 0.15), borderRadius: BorderRadius.circular(18)), child: Icon(Icons.close, size: 18, color: textSecondary)),
            ),
          ]),
          const SizedBox(height: 12),
          TextField(
            controller: _jsonCtrl,
            maxLines: 14,
            style: TextStyle(fontSize: 13, fontFamily: 'monospace', color: textPrimary, height: 1.5),
            decoration: InputDecoration(
              filled: true,
              fillColor: _isDark ? PixelTheme.darkBase : PixelTheme.surfaceVariant,
              contentPadding: const EdgeInsets.all(14),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: BorderSide.none),
              focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: PixelTheme.primary, width: 1.5)),
            ),
          ),
          const SizedBox(height: 12),
          if (_testResult != null)
            Container(
              width: double.infinity, padding: const EdgeInsets.all(10), margin: const EdgeInsets.only(bottom: 12),
              decoration: BoxDecoration(
                color: (_testResult!.startsWith('✓') ? PixelTheme.success : PixelTheme.error).withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: (_testResult!.startsWith('✓') ? PixelTheme.success : PixelTheme.error).withValues(alpha: 0.3)),
              ),
              child: Text(_testResult!, style: TextStyle(fontSize: 13, color: textPrimary)),
            ),
          Row(children: [
            Expanded(
              child: OutlinedButton(
                onPressed: _testing ? null : _testConnection,
                style: OutlinedButton.styleFrom(
                  foregroundColor: PixelTheme.primary,
                  side: BorderSide(color: PixelTheme.primary.withValues(alpha: 0.5)),
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                ),
                child: _testing ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)) : const Text('测试连接', style: TextStyle(fontSize: 14)),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: ElevatedButton(
                onPressed: _onSave,
                style: ElevatedButton.styleFrom(
                  backgroundColor: PixelTheme.primary, foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                ),
                child: Text(_isEditing ? '保存修改' : '添加', style: const TextStyle(fontSize: 14)),
              ),
            ),
          ]),
        ]),
      ),
    );
  }

  void _onSave() {
    final json = _parseJson();
    if (json == null) { ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('JSON 格式错误'))); return; }
    final name = (json['name'] as String?)?.trim() ?? '';
    final url = (json['url'] as String?)?.trim() ?? '';
    if (name.isEmpty || url.isEmpty) { ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('name 和 url 为必填字段'))); return; }
    Navigator.of(context).pop({
      'name': name, 'url': url,
      'description': json['description'] as String? ?? '',
      'headers': json['headers'] is Map ? Map<String, String>.from((json['headers'] as Map).map((k, v) => MapEntry(k.toString(), v.toString()))) : {},
      'timeout': json['timeout'] is int ? json['timeout'] as int : 30,
    });
  }

  Future<void> _testConnection() async {
    final json = _parseJson();
    if (json == null) { setState(() => _testResult = '✗ JSON 格式错误'); return; }
    final url = (json['url'] as String?)?.trim() ?? '';
    if (url.isEmpty) { setState(() => _testResult = '✗ url 字段为空'); return; }
    setState(() { _testing = true; _testResult = null; });
    try {
      final config = McpServerConfig(
        name: (json['name'] as String?)?.trim() ?? '_test', url: url,
        headers: json['headers'] is Map ? Map<String, String>.from((json['headers'] as Map).map((k, v) => MapEntry(k.toString(), v.toString()))) : null,
        timeout: Duration(seconds: json['timeout'] is int ? json['timeout'] as int : 30),
      );
      final client = McpClient(config: config);
      await client.initialize();
      final discovered = await client.discoverTools();
      client.disconnect();
      if (mounted) setState(() { _testing = false; _testResult = '✓ 连接成功，发现 ${discovered.length} 个工具'; });
    } catch (e) {
      if (mounted) setState(() { _testing = false; _testResult = '✗ 连接失败: $e'; });
    }
  }
}
