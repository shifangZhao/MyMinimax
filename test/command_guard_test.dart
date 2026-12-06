import 'package:flutter_test/flutter_test.dart';
import 'package:pocketagent/core/tools/command_guard.dart';

void main() {
  group('CommandGuard · 代码执行类', () {
    test('rm -rf / 被拦截', () {
      final v = CommandGuard.evaluate('python_run', {
        'code': 'import os\nos.system("rm -rf /")',
      });
      expect(v.blocked, true);
      expect(v.rule, anyOf('rm-root', 'rm-rf-broad'));
    });

    test('shutil.rmtree("/") 被拦截', () {
      final v = CommandGuard.evaluate('python_session', {
        'code': 'import shutil\nshutil.rmtree("/")',
      });
      expect(v.blocked, true);
      expect(v.reason, contains('已拒绝执行'));
    });

    test('fork 炸弹被拦截', () {
      final v = CommandGuard.evaluate('python_run', {
        'code': ':(){ :|:& };:',
      });
      expect(v.blocked, true);
      expect(v.rule, 'fork-bomb');
    });

    test('mkfs / dd 直写被拦截', () {
      expect(
        CommandGuard.evaluate('python_run', {'code': 'os.system("mkfs.ext4 /dev/sda1")'})
            .blocked,
        true,
      );
      expect(
        CommandGuard.evaluate('python_run', {'code': 'dd if=/dev/zero of=/dev/sda'})
            .blocked,
        true,
      );
    });

    test('普通代码放行', () {
      final v = CommandGuard.evaluate('python_run', {
        'code': 'print(sum(range(10)))\nimport json',
      });
      expect(v.blocked, false);
    });

    test('删除相对路径下的文件不误伤', () {
      final v = CommandGuard.evaluate('python_session', {
        'code': 'import os\nos.remove("tmp/a.txt")',
      });
      expect(v.blocked, false);
    });
  });

  group('CommandGuard · 文件类', () {
    test('删除受保护目录被拦截', () {
      expect(
        CommandGuard.evaluate('deleteFile', {'path': '/system/etc/hosts'}).blocked,
        true,
      );
      expect(
        CommandGuard.evaluate('deleteFile', {'path': '/data/data/com.other'}).blocked,
        true,
      );
    });

    test('根目录 / 被拦截', () {
      expect(CommandGuard.evaluate('deleteFile', {'path': '/'}).blocked, true);
      expect(CommandGuard.evaluate('deleteFile', {'path': '/sdcard'}).blocked, true);
    });

    test('通配符批量删除被拦截', () {
      expect(
        CommandGuard.evaluate('deleteFile', {'path': '/sdcard/DCIM/*'}).blocked,
        true,
      );
    });

    test('.. 越级路径被拦截', () {
      expect(
        CommandGuard.evaluate('writeFile', {'path': '../../etc/passwd'}).blocked,
        true,
      );
    });

    test('正常路径放行', () {
      expect(
        CommandGuard.evaluate('deleteFile', {'path': '/sdcard/Download/a.txt'})
            .blocked,
        false,
      );
    });
  });

  group('CommandGuard · 结果与规则', () {
    test('deniedResult 产出 denied 状态', () {
      final v = CommandGuard.evaluate('deleteFile', {'path': '/'});
      final r = CommandGuard.deniedResult('deleteFile', v);
      expect(r.success, false);
      expect(r.isDenied, true);
      expect(r.error, contains('已拦截'));
    });

    test('规则表非空', () {
      expect(CommandGuard.ruleCount, greaterThan(8));
    });
  });
}

