import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plai/data/models/task.dart';
import 'package:plai/data/repositories/task_repository.dart';
import 'package:plai/features/schedule/schedule_providers.dart';
import 'package:plai/features/schedule/task_detail_page.dart';

class _TaskRepository implements ITaskRepository {
  _TaskRepository(this.task);

  final Task? task;

  @override
  Future<Task?> getTaskById(int id) async => task;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Task _task({required String description}) => Task(
  id: 1,
  title: '测试任务',
  type: TaskType.todo,
  dueDate: DateTime(2030, 1, 5),
  description: description,
);

Widget _app(Task task) => ProviderScope(
  overrides: [taskRepositoryProvider.overrideWithValue(_TaskRepository(task))],
  child: const MaterialApp(home: TaskDetailPage(taskId: 1)),
);

void main() {
  testWidgets('非空描述可选取，复制按钮将原文写入剪贴板并提示成功', (WidgetTester tester) async {
    const description = '第一段描述；第二段也要完整复制。';
    String? copiedText;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        if (call.method == 'Clipboard.setData') {
          copiedText =
              (call.arguments as Map<Object?, Object?>)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    await tester.pumpWidget(_app(_task(description: description)));
    await tester.pumpAndSettle();

    expect(find.byType(SelectionArea), findsOneWidget);
    expect(find.text(description), findsOneWidget);
    expect(find.text('任务描述'), findsOneWidget);
    final titleRect = tester.getRect(find.text('任务描述'));
    final copyButton = find.byTooltip('复制描述');
    expect(copyButton, findsOneWidget);
    final copyRect = tester.getRect(copyButton);
    expect(copyRect.left, greaterThanOrEqualTo(titleRect.right));
    expect(copyRect.center.dy, titleRect.center.dy);
    await tester.tap(copyButton);
    await tester.pump();
    expect(copiedText, description);
    expect(find.text('已复制'), findsOneWidget);
  });

  testWidgets(
    '选择任务描述后点击描述外空白会清除选区',
    (WidgetTester tester) async {
      const description = '这是一段可以被用户选择的任务描述内容。';
      await tester.pumpWidget(_app(_task(description: description)));
      await tester.pumpAndSettle();

      final Finder descriptionText = find.byKey(
        const ValueKey('task_description_text'),
      );
      final RenderParagraph paragraph = tester.renderObject(
        find.descendant(of: descriptionText, matching: find.byType(RichText)),
      );
      final Offset selectionPoint = paragraph.localToGlobal(
        Offset(paragraph.size.width / 2, paragraph.size.height / 2),
      );
      await tester.longPressAt(selectionPoint);
      await tester.pumpAndSettle();

      expect(find.text('Copy'), findsOneWidget);
      expect(paragraph.selections, isNotEmpty);

      await tester.tapAt(const Offset(350, 550));
      await tester.pumpAndSettle();

      expect(paragraph.selections, isEmpty);
    },
    variant: const TargetPlatformVariant(<TargetPlatform>{
      TargetPlatform.android,
    }),
  );

  testWidgets('空描述不显示选择与复制入口', (WidgetTester tester) async {
    await tester.pumpWidget(_app(_task(description: '')));
    await tester.pumpAndSettle();

    expect(find.byTooltip('复制描述'), findsNothing);
    expect(find.byType(SelectionArea), findsNothing);
    expect(find.byKey(const ValueKey('task_description_text')), findsNothing);
    expect(find.text('暂无描述'), findsOneWidget);
  });
}
