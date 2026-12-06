/// 危险命令 / 危险操作的执行前拦截。
///
/// 移植自 AnyCode 的 `command_policy.rs` 思路，但按 PocketAgent 的能力面裁剪：
/// 本应用没有 shell 工具，真正的"危险命令"入口是
/// - 代码执行类工具：`python_run` / `python_session`
/// - 文件破坏类工具：`deleteFile` / `moveFile` / `writeFile` / `updateFile`
///
/// 拦截结果以 [ToolStatus.denied] 回灌给模型与 UI，而不是弹权限框。
library;

import '../../features/tools/domain/tool.dart';

/// 拦截判定结果。
class GuardVerdict {
  const GuardVerdict.allow()
      : blocked = false,
        reason = null,
        rule = null;

  const GuardVerdict.block(this.reason, {this.rule})
      : blocked = true;

  final bool blocked;
  final String? reason;
  final String? rule;
}

class _Rule {
  const _Rule(this.id, this.pattern, this.reason);

  final String id;
  final RegExp pattern;
  final String reason;
}

class CommandGuard {
  CommandGuard._();

  /// 代码执行类工具 —— 会对代码正文做危险模式扫描。
  static const Set<String> codeTools = {
    'python_run',
    'python_session',
  };

  /// 文件破坏类工具 —— 会做路径保护检查。
  static const Set<String> destructiveFileTools = {
    'deleteFile',
    'moveFile',
    'writeFile',
    'updateFile',
    'appendFile',
    'mkdir',
  };

  /// 危险命令模式。命中即拦截。
  static final List<_Rule> _rules = [
    _Rule(
      'rm-root',
      RegExp(r'\brm\s+(-{1,2}[\w-]+\s+)*/(\s|$|\*|\*)'),
      '递归删除根目录',
    ),
    _Rule(
      'rm-rf-broad',
      RegExp(r'\brm\s+-[a-zA-Z]*[rf][a-zA-Z]*\s+(/|\*)'),
      '强制递归删除系统路径',
    ),
    _Rule(
      'fork-bomb',
      RegExp(r':\s*\(\s*\)\s*\{.*:\s*\|\s*:'),
      'fork 炸弹',
    ),
    _Rule(
      'mkfs',
      RegExp(r'\bmkfs(\.[a-z0-9]+)?\b'),
      '格式化文件系统',
    ),
    _Rule(
      'dd-device',
      RegExp(r'\bdd\b[^\n]*\bof\s*=\s*/dev/'),
      '向块设备直写数据',
    ),
    _Rule(
      'redirect-block-device',
      RegExp(r'>\s*/dev/(sd[a-z]|block/|mmcblk)'),
      '覆盖块设备',
    ),
    _Rule(
      'chmod-root',
      RegExp(r'\bchmod\s+-R\s+777\s+/(\s|$)'),
      '把根目录权限改成 777',
    ),
    _Rule(
      'chown-root',
      RegExp(r'\bchown\s+-R\b[^\n]*\s/(\s|$)'),
      '递归修改根目录属主',
    ),
    _Rule(
      'python-rmtree-root',
      RegExp(r'''shutil\.rmtree\(\s*['"](/|/\*)['"]'''),
      'Python 递归删除根目录',
    ),
    _Rule(
      'python-remove-root',
      RegExp(r'''os\.(remove|unlink|rmdir)\(\s*['"](/|/\*)['"]'''),
      'Python 删除根目录文件',
    ),
    _Rule(
      'python-open-device',
      RegExp(r'''open\(\s*['"]/dev/(block/|sd[a-z]|mmcblk)'''),
      'Python 直接写块设备',
    ),
    _Rule(
      'python-suppress-warnings-shell',
      RegExp(r'subprocess\.\w+\([^)]*shell\s*=\s*True[^)]*rm\s+-[rf]'),
      'Python 调用 shell 递归删除',
    ),
    _Rule(
      'shutdown-device',
      RegExp(r'\b(systemctl\s+(poweroff|reboot|halt)|shutdown\s+-[hr])'),
      '关机 / 重启系统',
    ),
  ];

  /// 受保护路径前缀（大小写敏感，Android 语义）。
  static const List<String> _protectedPrefixes = [
    '/system',
    '/vendor',
    '/product',
    '/proc',
    '/sys',
    '/dev',
    '/data/app',
    '/data/system',
    '/data/data',
    '/storage/emulated/0/Android/data',
  ];

  /// 危险的"目标路径"（只有路径本身，不带通配符也拦）。
  static const Set<String> _protectedExact = {
    '/',
    '/data',
    '/storage',
    '/storage/emulated',
    '/storage/emulated/0',
    '/sdcard',
    '/mnt',
    '/etc',
  };

  /// 对一次工具调用做判定。
  static GuardVerdict evaluate(String toolName, Map<String, dynamic> args) {
    // 1) 代码执行类：扫描代码正文
    if (codeTools.contains(toolName)) {
      final code = _collectStrings(args);
      if (code.isNotEmpty) {
        final hit = _matchRules(code);
        if (hit != null) {
          return GuardVerdict.block(
            '检测到${hit.reason}（规则 ${hit.id}），已拒绝执行',
            rule: hit.id,
          );
        }
      }
      return const GuardVerdict.allow();
    }

    // 2) 文件破坏类：路径保护
    if (destructiveFileTools.contains(toolName)) {
      final rawPath = args['path'] ?? args['from'] ?? args['to'] ?? args['filePath'];
      if (rawPath is String && rawPath.trim().isNotEmpty) {
        final verdict = _checkPath(toolName, rawPath.trim());
        if (verdict != null) return verdict;
      }
      return const GuardVerdict.allow();
    }

    // 3) 其它工具：任何字符串参数里出现危险命令模式都拦
    if (toolName.startsWith('mcp__') || toolName.contains('_command')) {
      final text = _collectStrings(args);
      final hit = _matchRules(text);
      if (hit != null) {
        return GuardVerdict.block(
          '检测到${hit.reason}（规则 ${hit.id}），已拒绝执行',
          rule: hit.id,
        );
      }
    }

    return const GuardVerdict.allow();
  }

  /// 生成被拦截时的统一结果（供 ToolExecutor 直接返回）。
  static ToolResult deniedResult(String toolName, GuardVerdict verdict) =>
      ToolResult(
        toolName: toolName,
        success: false,
        output: '',
        error: '已拦截：${verdict.reason ?? '危险操作'}',
        status: ToolStatus.denied,
      );

  // ── internals ──

  static _Rule? _matchRules(String text) {
    if (text.trim().isEmpty) return null;
    for (final rule in _rules) {
      if (rule.pattern.hasMatch(text)) return rule;
    }
    return null;
  }

  static GuardVerdict? _checkPath(String toolName, String path) {
    final normalized = path.replaceAll('\\', '/');
    if (normalized.contains('..')) {
      return const GuardVerdict.block(
        '路径包含 .. 越级跳转，已拒绝执行',
        rule: 'path-traversal',
      );
    }
    if (normalized.contains('*') || normalized.endsWith('/')) {
      return GuardVerdict.block(
        '路径含通配符或目录批量删除（$path），已拒绝执行',
        rule: 'wildcard-path',
      );
    }
    final compact = normalized.replaceAll(RegExp(r'/+'), '/');
    if (_protectedExact.contains(compact)) {
      return GuardVerdict.block(
        '目标路径 $compact 是系统级目录，已拒绝执行',
        rule: 'protected-root',
      );
    }
    for (final prefix in _protectedPrefixes) {
      if (compact == prefix || compact.startsWith('$prefix/')) {
        return GuardVerdict.block(
          '目标路径位于受保护目录 $prefix，已拒绝执行',
          rule: 'protected-prefix',
        );
      }
    }
    return null;
  }

  /// 递归收集参数里的字符串（最深 3 层），用于模式扫描。
  static String _collectStrings(dynamic value, [int depth = 0]) {
    if (depth > 3) return '';
    if (value is String) return value;
    if (value is Map) {
      final buf = StringBuffer();
      for (final v in value.values) {
        final s = _collectStrings(v, depth + 1);
        if (s.isNotEmpty) {
          if (buf.isNotEmpty) buf.write('\n');
          buf.write(s);
        }
      }
      return buf.toString();
    }
    if (value is Iterable) {
      final buf = StringBuffer();
      for (final v in value) {
        final s = _collectStrings(v, depth + 1);
        if (s.isNotEmpty) {
          if (buf.isNotEmpty) buf.write('\n');
          buf.write(s);
        }
      }
      return buf.toString();
    }
    return '';
  }

  /// 测试用：规则数量
  static int get ruleCount => _rules.length;
}
