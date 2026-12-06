import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:plai/data/models/chat_message.dart';
import 'package:plai/features/ai/ai_message_bubble.dart';

void main() {
  testWidgets('用户与 AI 消息均提供可选择的正文，不提供一键复制', (WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              AiMessageBubble(role: ChatRole.user, content: '用户消息'),
              AiMessageBubble(role: ChatRole.assistant, content: 'AI 回复'),
            ],
          ),
        ),
      ),
    );

    expect(find.byType(SelectionArea), findsNWidgets(2));
    expect(find.byKey(const ValueKey('ai_message_body')), findsNWidgets(2));
    expect(find.byIcon(Icons.copy), findsNothing);
    expect(find.byTooltip('复制'), findsNothing);
  });

  testWidgets(
    '选择 AI 消息正文后点击消息外空白会清除选区',
    (WidgetTester tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Stack(
              children: [
                Positioned(
                  left: 20,
                  top: 20,
                  child: AiMessageBubble(
                    role: ChatRole.assistant,
                    content: '这是一段可以被用户选择的 AI 对话内容。',
                  ),
                ),
                Positioned(left: 20, top: 180, child: Text('消息列表空白处')),
              ],
            ),
          ),
        ),
      );

      final RenderParagraph paragraph = tester.renderObject(
        find.descendant(
          of: find.byKey(const ValueKey('ai_message_body')),
          matching: find.byType(RichText),
        ),
      );
      final Offset selectionPoint = paragraph.localToGlobal(
        paragraph.getOffsetForCaret(
          const TextPosition(offset: 8),
          const Rect.fromLTWH(0, 0, 2, 20),
        ),
      );
      final TestGesture gesture = await tester.startGesture(selectionPoint);
      await tester.pump(const Duration(milliseconds: 500));
      await gesture.up();
      await tester.pumpAndSettle();

      expect(paragraph.selections, isNotEmpty);
      expect(find.text('Copy'), findsOneWidget);

      await tester.tap(find.text('Copy'));
      await tester.pump();
      expect(paragraph.selections, isEmpty);

      final TestGesture secondGesture = await tester.startGesture(
        selectionPoint,
      );
      await tester.pump(const Duration(milliseconds: 500));
      await secondGesture.up();
      await tester.pumpAndSettle();
      expect(paragraph.selections, isNotEmpty);

      await tester.tapAt(const Offset(350, 350));
      await tester.pumpAndSettle();

      expect(paragraph.selections, isEmpty);
    },
    variant: const TargetPlatformVariant(<TargetPlatform>{
      TargetPlatform.android,
    }),
  );

  testWidgets('流式消息正文仍可选择，空消息和工具消息不渲染复制按钮', (WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: Column(
            children: [
              AiMessageBubble(
                role: ChatRole.assistant,
                content: '正在生成',
                streaming: true,
              ),
              AiMessageBubble(role: ChatRole.assistant, content: ''),
              AiMessageBubble(role: ChatRole.tool, content: '{"ok":true}'),
            ],
          ),
        ),
      ),
    );

    expect(find.byKey(const ValueKey('ai_message_body')), findsNWidgets(2));
    expect(find.byType(SelectionArea), findsNWidgets(2));
    expect(find.byIcon(Icons.copy), findsNothing);
    expect(find.byTooltip('复制'), findsNothing);
  });
}
