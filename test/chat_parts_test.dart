import 'package:flutter_test/flutter_test.dart';
import 'package:pocketagent/features/chat/domain/chat_part.dart';
import 'package:pocketagent/features/tools/domain/tool.dart';

ToolResult _ok(String out) =>
    ToolResult(toolName: 't', success: true, output: out, status: ToolStatus.ok);

void main() {
  group('ChatParts 段合并', () {
    test('连续工具调用合并为一个工具段', () {
      var parts = <ChatPart>[];
      parts = ChatParts.appendToolStep(parts,
          const ToolStep(callId: 'a', name: 'readFile', argsSummary: 'p'));
      parts = ChatParts.appendToolStep(parts,
          const ToolStep(callId: 'b', name: 'grep', argsSummary: 'q'));

      expect(parts.length, 1);
      expect(parts.single.isTool, true);
      expect(parts.single.steps.length, 2);
    });

    test('text 段会打断工具组', () {
      var parts = <ChatPart>[];
      parts = ChatParts.appendToolStep(parts,
          const ToolStep(callId: 'a', name: 'readFile', argsSummary: 'p'));
      parts.add(ChatPart.text('中间结论'));
      parts = ChatParts.appendToolStep(parts,
          const ToolStep(callId: 'b', name: 'grep', argsSummary: 'q'));

      expect(parts.length, 3);
      expect(parts[1].kind, ChatPartKind.text);
      expect(parts[2].isTool, true);
      expect(parts[2].steps.length, 1);
    });

    test('updateToolStep 只翻状态，不改变段序', () {
      var parts = <ChatPart>[
        ChatPart.text('先说一句'),
      ];
      const running = ToolStep(callId: 'a', name: 'deleteFile', argsSummary: '');
      parts = ChatParts.appendToolStep(parts, running);
      final before = parts.map((p) => p.kind).toList();

      parts = ChatParts.updateToolStep(
        parts,
        const ToolStep(
          callId: 'a',
          name: 'deleteFile',
          argsSummary: '',
          status: ToolStepStatus.denied,
          output: '已拦截：受保护目录',
          durationMs: 3,
        ),
      );

      expect(parts.map((p) => p.kind).toList(), before);
      expect(parts.last.steps.single.status, ToolStepStatus.denied);
      expect(parts.last.errorCount, 1);
      expect(parts.last.runningCount, 0);
    });

    test('withLiveTail 把正在生成的 text/thinking 放在尾部', () {
      final committed = <ChatPart>[
        ChatPart.thinking('第一轮思考'),
        ChatPart.text('第一轮正文'),
      ];
      final live = ChatParts.withLiveTail(committed,
          thinking: '第二轮思考', text: '第二轮正文');

      expect(live.map((p) => p.kind).toList(), [
        ChatPartKind.thinking,
        ChatPartKind.text,
        ChatPartKind.thinking,
        ChatPartKind.text,
      ]);
      expect(committed.length, 2, reason: 'live 尾段不能污染已提交段');
    });

    test('跨轮文本拼接（修多轮覆盖）', () {
      final parts = <ChatPart>[
        ChatPart.text('第一轮'),
        ChatPart.tool([
          const ToolStep(callId: 'a', name: 'readFile', argsSummary: ''),
        ]),
        ChatPart.text('第二轮'),
      ];
      expect(ChatParts.textOf(parts), '第一轮\n\n第二轮');
      expect(ChatParts.textOf(parts, liveText: '第三轮'), '第一轮\n\n第二轮\n\n第三轮');
    });

    test('JSON 编解码可往返，工具状态不丢', () {
      final parts = <ChatPart>[
        ChatPart.thinking('想法'),
        ChatPart.text('正文'),
        ChatPart.tool([
          const ToolStep(
            callId: 'a',
            name: 'python_run',
            argsSummary: 'code: print(1)',
            argsFull: '{"code":"print(1)"}',
            status: ToolStepStatus.error,
            output: 'Traceback',
            durationMs: 12,
          ),
        ]),
      ];
      final decoded = ChatParts.decode(ChatParts.encode(parts));

      expect(decoded.length, 3);
      expect(decoded[0].kind, ChatPartKind.thinking);
      expect(decoded[2].steps.single.status, ToolStepStatus.error);
      expect(decoded[2].steps.single.durationMs, 12);
      expect(decoded[2].steps.single.argsFull, '{"code":"print(1)"}');
    });

    test('toolStepCount / hasRunningTool', () {
      final parts = <ChatPart>[
        ChatPart.tool([
          const ToolStep(callId: 'a', name: 'x', argsSummary: ''),
          const ToolStep(callId: 'b', name: 'y', argsSummary: ''),
        ]),
        ChatPart.tool([
          const ToolStep(callId: 'c', name: 'z', argsSummary: ''),
        ]),
      ];
      expect(ChatParts.toolStepCount(parts), 3);
      expect(ChatParts.hasRunningTool(parts), true);
    });
  });

  group('ToolResult.classify', () {
    test('exit_code 非 0 → error', () {
      final r = ToolResult.classify(
          toolName: 'python_run', content: '{"exit_code":1,"stdout":"x"}');
      expect(r.resolvedStatus, ToolStatus.error);
      expect(r.exitCode, 1);
      expect(r.success, false);
    });

    test('文本 Exit 协议', () {
      final r = ToolResult.classify(
          toolName: 'python_run', content: 'Exit: 2\n[...truncated]');
      expect(r.resolvedStatus, ToolStatus.error);
      expect(r.exitCode, 2);
    });

    test('Permission / Blocked → denied', () {
      expect(
        ToolResult.classify(toolName: 'x', content: 'Permission denied').resolvedStatus,
        ToolStatus.denied,
      );
      expect(
        ToolResult.classify(toolName: 'x', content: 'Blocked: 越界').resolvedStatus,
        ToolStatus.denied,
      );
    });

    test('[cancelled] → cancelled', () {
      expect(
        ToolResult.classify(toolName: 'x', content: '[cancelled by user]')
            .resolvedStatus,
        ToolStatus.cancelled,
      );
    });

    test('正常文本 → ok', () {
      final r = ToolResult.classify(toolName: 'x', content: 'ok\nall good');
      expect(r.resolvedStatus, ToolStatus.ok);
      expect(r.success, true);
    });

    test('成功结果不会被误判（含中文标点）', () {
      final r = ToolResult.classify(toolName: 'x', content: '已完成：3 个文件');
      expect(r.resolvedStatus, ToolStatus.ok);
    });
  });

  group('ToolStep.fromResult', () {
    test('denied 结果映射为 denied 步骤并保留时长', () {
      final step = ToolStep.fromResult(
        callId: 'a',
        name: 'deleteFile',
        argsSummary: 'path: /system',
        result: ToolResult(
          toolName: 'deleteFile',
          success: false,
          output: '',
          error: '已拦截：受保护目录',
          status: ToolStatus.denied,
          durationMs: 2,
        ),
      );
      expect(step.status, ToolStepStatus.denied);
      expect(step.isError, true);
      expect(step.output, '已拦截：受保护目录');
      expect(step.durationMs, 2);
    });

    test('成功结果保留输出', () {
      final step = ToolStep.fromResult(
        callId: 'a',
        name: 'readFile',
        argsSummary: 'path: a.txt',
        result: _ok('hello'),
      );
      expect(step.status, ToolStepStatus.ok);
      expect(step.output, 'hello');
    });
  });
}
