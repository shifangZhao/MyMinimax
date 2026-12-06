import 'dart:convert';

import 'package:flutter/material.dart';

import '../../../app/theme.dart';
import '../../settings/presentation/widgets/settings_widgets.dart';
import '../data/python_script_service.dart';
import '../domain/python_script.dart';

/// 脚本库：保存常用 Python 代码，支持手动运行、定时运行与运行历史。
class PythonScriptsPage extends StatefulWidget {
  const PythonScriptsPage({super.key});

  @override
  State<PythonScriptsPage> createState() => _PythonScriptsPageState();
}

class _PythonScriptsPageState extends State<PythonScriptsPage> {
  final PythonScriptService _service = PythonScriptService.instance;
  List<PythonScript> _scripts = const [];
  bool _loading = true;
  String? _runningId;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final list = await _service.listScripts();
    if (!mounted) return;
    setState(() {
      _scripts = list;
      _loading = false;
    });
  }

  Future<void> _openEditor([PythonScript? script]) async {
    final changed = await Navigator.of(context).push<bool>(
      MaterialPageRoute(builder: (_) => _ScriptEditorPage(script: script)),
    );
    if (changed == true) await _load();
  }

  Future<void> _run(PythonScript script) async {
    setState(() => _runningId = script.id);
    final result = await _service.runScript(script);
    if (!mounted) return;
    setState(() => _runningId = null);
    await _load();
    if (!mounted) return;
    await _showResult(
      title: script.name,
      success: result.success,
      exitCode: result.exitCode,
      durationMs: result.durationMs,
      output: result.output,
      error: result.error,
    );
  }

  Future<void> _showResult({
    required String title,
    required bool success,
    int? exitCode,
    int? durationMs,
    required String output,
    String? error,
  }) async {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final muted = isDark ? PixelTheme.darkTextMuted : PixelTheme.textMuted;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor:
          isDark ? PixelTheme.darkSurface : PixelTheme.surfaceElevated,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
      ),
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.6,
        maxChildSize: 0.92,
        builder: (ctx, controller) => ListView(
          controller: controller,
          padding: const EdgeInsets.all(16),
          children: [
            Row(
              children: [
                Icon(
                  success ? Icons.check_circle_outline : Icons.error_outline,
                  size: 18,
                  color: success ? PixelTheme.success : PixelTheme.error,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w700,
                      color: isDark
                          ? PixelTheme.darkPrimaryText
                          : PixelTheme.textPrimary,
                    ),
                  ),
                ),
                if (exitCode != null)
                  Text('exit $exitCode',
                      style: TextStyle(fontSize: 12, color: muted)),
                if (durationMs != null) ...[
                  const SizedBox(width: 8),
                  Text(_formatDuration(durationMs),
                      style: TextStyle(fontSize: 12, color: muted)),
                ],
              ],
            ),
            if (error != null && error.isNotEmpty) ...[
              const SizedBox(height: 12),
              Text(error,
                  style: const TextStyle(fontSize: 12.5, color: PixelTheme.error)),
            ],
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xFF0F0F1A),
                borderRadius: BorderRadius.circular(8),
              ),
              child: SelectableText(
                output.trim().isEmpty ? '（无输出）' : output,
                style: const TextStyle(
                  fontSize: 12,
                  height: 1.5,
                  fontFamily: 'monospace',
                  color: Color(0xFFD5D5E5),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _openSchedule(PythonScript script) async {
    final minutes = TextEditingController(
      text: script.scheduleIntervalSeconds > 0
          ? (script.scheduleIntervalSeconds ~/ 60).toString()
          : '60',
    );
    var enabled = script.scheduleEnabled;
    final saved = await showDialog<({bool enabled, int minutes})>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setInner) => AlertDialog(
          title: const Text('定时运行'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('启用定时'),
                value: enabled,
                onChanged: (v) => setInner(() => enabled = v),
              ),
              if (enabled) ...[
                const SizedBox(height: 8),
                TextField(
                  controller: minutes,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(
                    labelText: '间隔（分钟）',
                    helperText: '仅在 App 运行时触发，最小 1 分钟',
                  ),
                ),
              ],
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(ctx).pop(),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(ctx).pop((
                enabled: enabled,
                minutes: int.tryParse(minutes.text.trim()) ?? 60,
              )),
              child: const Text('保存'),
            ),
          ],
        ),
      ),
    );
    minutes.dispose();
    if (saved == null) return;
    await _service.setSchedule(
      script,
      enabled: saved.enabled,
      intervalSeconds: (saved.minutes <= 0 ? 60 : saved.minutes * 60),
    );
    if (!mounted) return;
    await _load();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(saved.enabled ? '已开启定时运行' : '已关闭定时运行'),
    ));
  }

  Future<void> _showHistory(PythonScript script) async {
    final runs = await _service.listRuns(script.id);
    if (!mounted) return;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final muted = isDark ? PixelTheme.darkTextMuted : PixelTheme.textMuted;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor:
          isDark ? PixelTheme.darkSurface : PixelTheme.surfaceElevated,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
      ),
      builder: (ctx) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.55,
        maxChildSize: 0.9,
        builder: (ctx, controller) => ListView(
          controller: controller,
          padding: const EdgeInsets.all(16),
          children: [
            Text('${script.name} · 运行历史',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w700,
                  color: isDark
                      ? PixelTheme.darkPrimaryText
                      : PixelTheme.textPrimary,
                )),
            const SizedBox(height: 8),
            if (runs.isEmpty)
              Padding(
                padding: const EdgeInsets.all(20),
                child: Text('还没有运行记录', style: TextStyle(color: muted)),
              ),
            for (final run in runs)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: Icon(
                  run.success ? Icons.check_circle_outline : Icons.error_outline,
                  color: run.success ? PixelTheme.success : PixelTheme.error,
                  size: 18,
                ),
                title: Text(
                  '${_formatTime(run.startedAt)} · ${run.trigger == 'schedule' ? '定时' : '手动'}',
                  style: const TextStyle(fontSize: 13),
                ),
                subtitle: Text(
                  '${run.durationMs == null ? '' : '${_formatDuration(run.durationMs!)} · '}'
                  '${run.success ? '成功' : (run.error ?? '失败')}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, color: muted),
                ),
                trailing: const Icon(Icons.chevron_right, size: 18),
                onTap: () => _showResult(
                  title: '${script.name} · ${_formatTime(run.startedAt)}',
                  success: run.success,
                  exitCode: run.exitCode,
                  durationMs: run.durationMs,
                  output: run.output ?? '',
                  error: run.error,
                ),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _delete(PythonScript script) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('删除脚本'),
        content: Text('确定删除「${script.name}」及其运行历史？'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await _service.deleteScript(script.id);
    if (!mounted) return;
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final muted = isDark ? PixelTheme.darkTextMuted : PixelTheme.textMuted;
    return SettingsScaffold(
      title: 'Python 脚本',
      showBack: true,
      trailing: IconButton(
        tooltip: '新建脚本',
        icon: const Icon(Icons.add_rounded),
        color: isDark ? PixelTheme.darkPrimaryText : PixelTheme.textPrimary,
        onPressed: () => _openEditor(),
      ),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 6, 4, 12),
          child: Text(
            '把常用 Python 代码存成脚本，随时运行或定时执行。'
            '执行时会镜像工作区，脚本可直接读写工作区文件；'
            '定时任务仅在 App 运行时触发。',
            style: TextStyle(fontSize: 12.5, height: 1.6, color: muted),
          ),
        ),
        if (_loading)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 40),
            child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
          )
        else if (_scripts.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 40),
            child: Center(
              child: Text('还没有脚本，点右上角 + 新建',
                  style: TextStyle(fontSize: 13, color: muted)),
            ),
          )
        else
          for (final script in _scripts) _buildCard(script),
      ],
    );
  }

  Widget _buildCard(PythonScript script) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final muted = isDark ? PixelTheme.darkTextMuted : PixelTheme.textMuted;
    final titleColor =
        isDark ? PixelTheme.darkPrimaryText : PixelTheme.textPrimary;
    final running = _runningId == script.id;
    final scheduleText = script.scheduleEnabled
        ? '定时：每 ${(script.scheduleIntervalSeconds / 60).round()} 分钟'
        : '未开启定时';

    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.fromLTRB(14, 12, 8, 8),
      decoration: BoxDecoration(
        color: SettingsTokens.panel(context),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: SettingsTokens.hairline(context), width: 0.8),
        boxShadow: SettingsTokens.shadow(context),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(Icons.code_rounded,
                  size: 18, color: PixelTheme.brandBlue),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  script.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w600,
                    color: titleColor,
                  ),
                ),
              ),
              PopupMenuButton<String>(
                icon: Icon(Icons.more_horiz, size: 20, color: muted),
                onSelected: (value) {
                  switch (value) {
                    case 'edit':
                      _openEditor(script);
                      break;
                    case 'schedule':
                      _openSchedule(script);
                      break;
                    case 'history':
                      _showHistory(script);
                      break;
                    case 'delete':
                      _delete(script);
                      break;
                  }
                },
                itemBuilder: (_) => const [
                  PopupMenuItem(value: 'edit', child: Text('编辑')),
                  PopupMenuItem(value: 'schedule', child: Text('定时运行')),
                  PopupMenuItem(value: 'history', child: Text('运行历史')),
                  PopupMenuItem(value: 'delete', child: Text('删除')),
                ],
              ),
            ],
          ),
          if (script.description.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              script.description,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12.5, color: muted),
            ),
          ],
          const SizedBox(height: 6),
          Text(
            '$scheduleText · ${script.runCount > 0 ? '已运行 ${script.runCount} 次' : '尚未运行'}'
            '${script.lastStatus == null ? '' : ' · 上次${script.lastStatus == 'success' ? '成功' : '失败'}'}',
            style: TextStyle(fontSize: 11.5, color: muted),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              const Spacer(),
              TextButton.icon(
                onPressed: running ? null : () => _run(script),
                icon: running
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 1.6),
                      )
                    : const Icon(Icons.play_arrow_rounded, size: 18),
                label: Text(running ? '运行中' : '运行'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ScriptEditorPage extends StatefulWidget {
  const _ScriptEditorPage({this.script});

  final PythonScript? script;

  @override
  State<_ScriptEditorPage> createState() => _ScriptEditorPageState();
}

class _ScriptEditorPageState extends State<_ScriptEditorPage> {
  late final TextEditingController _name;
  late final TextEditingController _description;
  late final TextEditingController _code;
  late final TextEditingController _params;
  late final TextEditingController _timeoutSeconds;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final script = widget.script;
    _name = TextEditingController(text: script?.name ?? '');
    _description = TextEditingController(text: script?.description ?? '');
    _code = TextEditingController(text: script?.code ?? 'print("hello")');
    _params = TextEditingController(
      text: script != null && script.params.isNotEmpty
          ? const JsonEncoder.withIndent('  ').convert(script.params)
          : '',
    );
    _timeoutSeconds = TextEditingController(
      text: ((script?.timeoutMs ?? 60000) ~/ 1000).toString(),
    );
  }

  @override
  void dispose() {
    _name.dispose();
    _description.dispose();
    _code.dispose();
    _params.dispose();
    _timeoutSeconds.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    final name = _name.text.trim();
    if (name.isEmpty) {
      _toast('请填写脚本名称');
      return;
    }
    if (_code.text.trim().isEmpty) {
      _toast('脚本代码不能为空');
      return;
    }
    final paramsText = _params.text.trim();
    if (paramsText.isNotEmpty && !_isJsonObject(paramsText)) {
      _toast('参数必须是 JSON 对象，例如 {"a": 1}');
      return;
    }
    final timeoutSeconds = int.tryParse(_timeoutSeconds.text.trim()) ?? 60;

    setState(() => _saving = true);
    if (widget.script == null) {
      await PythonScriptService.instance.createScript(
        name: name,
        description: _description.text.trim(),
        code: _code.text,
        paramsJson: paramsText.isEmpty ? '{}' : paramsText,
        timeoutMs: (timeoutSeconds * 1000).clamp(1000, 300000),
      );
    } else {
      await PythonScriptService.instance.saveScript(widget.script!.copyWith(
        name: name,
        description: _description.text.trim(),
        code: _code.text,
        paramsJson: paramsText.isEmpty ? '{}' : paramsText,
        timeoutMs: (timeoutSeconds * 1000).clamp(1000, 300000),
        updatedAt: DateTime.now(),
      ));
    }
    if (!mounted) return;
    Navigator.of(context).pop(true);
  }

  bool _isJsonObject(String text) {
    final decoded = _tryDecode(text);
    return decoded is Map;
  }

  Object? _tryDecode(String text) {
    try {
      return const JsonDecoder().convert(text);
    } catch (_) {
      return null;
    }
  }

  void _toast(String message) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    return Scaffold(
      backgroundColor: SettingsTokens.bg(context),
      appBar: AppBar(
        title: Text(widget.script == null ? '新建脚本' : '编辑脚本'),
        actions: [
          TextButton(
            onPressed: _saving ? null : _save,
            child: Text(_saving ? '保存中…' : '保存'),
          ),
        ],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
          children: [
            TextField(
              controller: _name,
              decoration: const InputDecoration(labelText: '名称'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _description,
              decoration: const InputDecoration(labelText: '描述（可选）'),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _code,
              minLines: 14,
              maxLines: 30,
              style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
              decoration: const InputDecoration(
                labelText: 'Python 代码',
                alignLabelWithHint: true,
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _params,
              minLines: 2,
              maxLines: 6,
              style: const TextStyle(fontFamily: 'monospace', fontSize: 13),
              decoration: const InputDecoration(
                labelText: '参数默认值（JSON 对象，可选）',
                hintText: '{"date": "2026-01-01"}',
                helperText: '代码里通过 params["date"] 读取',
                alignLabelWithHint: true,
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _timeoutSeconds,
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(
                labelText: '超时（秒）',
                helperText: '默认 60 秒，最大 300 秒',
              ),
            ),
            const SizedBox(height: 20),
            Text(
              '脚本执行时会把工作区镜像到沙箱，可直接用相对路径读写工作区文件；'
              '新增/修改的文件执行后回写。',
              style: TextStyle(
                fontSize: 12,
                height: 1.6,
                color: isDark ? PixelTheme.darkTextMuted : PixelTheme.textMuted,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

String _formatDuration(int ms) =>
    ms < 1000 ? '${ms}ms' : '${(ms / 1000).toStringAsFixed(1)}s';

String _formatTime(DateTime time) {
  String two(int v) => v.toString().padLeft(2, '0');
  return '${time.month}/${time.day} ${two(time.hour)}:${two(time.minute)}';
}
