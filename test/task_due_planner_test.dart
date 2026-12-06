import 'package:flutter_test/flutter_test.dart';
import 'package:pocketagent/features/tasks/domain/task.dart';
import 'package:pocketagent/features/tasks/domain/task_due_planner.dart';

Task _task({
  TaskType type = TaskType.recurring,
  TaskStatus status = TaskStatus.active,
  String catchUpPolicy = 'skip',
  int intervalSeconds = 3600,
  DateTime? nextRunAt,
}) =>
    Task(
      id: 'task_test',
      title: '测试任务',
      description: '',
      type: type,
      status: status,
      intervalSeconds: intervalSeconds,
      nextRunAt: nextRunAt,
      catchUpPolicy: catchUpPolicy,
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    );

void main() {
  final now = DateTime(2026, 12, 5, 12);

  test('未到期不动作', () {
    final task = _task(nextRunAt: now.add(const Duration(minutes: 1)));
    expect(TaskDuePlanner.decide(task, now).kind, DueDecisionKind.none);
  });

  test('没有下次触发时间不动作', () {
    expect(TaskDuePlanner.decide(_task(), now).kind, DueDecisionKind.none);
  });

  test('非活跃任务不动作', () {
    final task = _task(
      status: TaskStatus.paused,
      nextRunAt: now.subtract(const Duration(hours: 1)),
    );
    expect(TaskDuePlanner.decide(task, now).kind, DueDecisionKind.none);
  });

  test('周期任务 run_once 到期补跑一次，用原计划时刻', () {
    final due = now.subtract(const Duration(hours: 2));
    final decision = TaskDuePlanner.decide(
      _task(catchUpPolicy: 'run_once', nextRunAt: due),
      now,
    );
    expect(decision.kind, DueDecisionKind.run);
    expect(decision.scheduledAt, due);
  });

  test('周期任务 skip 到期记录错过，不补跑', () {
    final due = now.subtract(const Duration(hours: 2));
    final decision = TaskDuePlanner.decide(
      _task(catchUpPolicy: 'skip', nextRunAt: due),
      now,
    );
    expect(decision.kind, DueDecisionKind.miss);
    expect(decision.scheduledAt, due);
  });

  test('一次性任务 run_once 到期补跑', () {
    final due = now.subtract(const Duration(minutes: 5));
    final decision = TaskDuePlanner.decide(
      _task(
        type: TaskType.scheduled,
        catchUpPolicy: 'run_once',
        nextRunAt: due,
      ),
      now,
    );
    expect(decision.kind, DueDecisionKind.run);
    expect(decision.scheduledAt, due);
  });

  test('一次性任务 skip 到期直接记录错过', () {
    final due = now.subtract(const Duration(minutes: 5));
    final decision = TaskDuePlanner.decide(
      _task(
        type: TaskType.countdown,
        catchUpPolicy: 'skip',
        nextRunAt: due,
      ),
      now,
    );
    expect(decision.kind, DueDecisionKind.miss);
  });

  test('多次错过只针对第一个计划时刻做决策', () {
    final firstMissed = now.subtract(const Duration(hours: 5));
    final decision = TaskDuePlanner.decide(
      _task(
        catchUpPolicy: 'run_once',
        intervalSeconds: 3600,
        nextRunAt: firstMissed,
      ),
      now,
    );
    expect(decision.kind, DueDecisionKind.run);
    expect(decision.scheduledAt, firstMissed);
  });
}
